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

EchelonFX | Virtual Lights

Adds up to three configurable screen-space lights with animated motion,
visibility, highlights, and shafts.

===============================================================================*/

#include "../Core/EchelonFX_Kernel.fxh"
#include "../Core/EchelonFX_Upsampling.fxh"
#include "../Core/EchelonFX_RayTracingState.fxh"
#include "../Core/EchelonFX_AdaptiveSampling.fxh"
#include "../Core/EchelonFX_Compositing.fxh"
#include "../Core/EchelonFX_FilmGrain.fxh"
#include "../Core/EchelonFX_ChromaticAberration.fxh"
#include "../Core/EchelonFX_HighlightCore.fxh"
#include "../Core/EchelonFX_LightShaftCore.fxh"
#include "../Core/EchelonFX_VolumetricCore.fxh"
#include "../Core/EchelonFX_VolumetricNoiseColor.fxh"
#include "../Core/EchelonFX_VolumetricVirtualLightsCore.fxh"
#include "../Core/EchelonFX_RayTracing.fxh"
#include "../Core/EchelonFX_CameraProjection.fxh"
#include "../Core/EchelonFX_RayTracingSpatial.fxh"

#include "../Core/EchelonFX_Motion.fxh"
#include "../Core/EchelonFX_RadianceReservoir.fxh"

texture2D EchelonFX_VL_USRR_History < pooled = false; >
{
    Width = BUFFER_WIDTH;
    Height = BUFFER_HEIGHT;
    Format = RGBA16F;
};
sampler2D EFX_VL_USRR_HistoryPoint
{
    Texture = EchelonFX_VL_USRR_History;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};
texture2D EchelonFX_VL_USRR_HistoryMeta < pooled = false; >
{
    Width = BUFFER_WIDTH;
    Height = BUFFER_HEIGHT;
    Format = RGBA16F;
};
sampler2D EFX_VL_USRR_HistoryMetaPoint
{
    Texture = EchelonFX_VL_USRR_HistoryMeta;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};
texture2D EchelonFX_VL_USRR_HistoryNormal < pooled = false; >
{
    Width = BUFFER_WIDTH;
    Height = BUFFER_HEIGHT;
    Format = RG16F;
};
sampler2D EFX_VL_USRR_HistoryNormalPoint
{
    Texture = EchelonFX_VL_USRR_HistoryNormal;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};

/*
 * Reduced shaft-source integration scratch. Only per-light radial scene
 * source taps are evaluated here; receiver depth, visibility, Light Shaft Core
 * resolve, light cores, highlights, regional composition and USRR stay full res.
 */
texture2D EFX_VL_HalfDepthGuide < pooled = true; >
{ Width = (BUFFER_WIDTH + 1) / 2; Height = (BUFFER_HEIGHT + 1) / 2; Format = RGBA16F; };
sampler2D EFX_VL_HalfDepthGuidePoint
{ Texture = EFX_VL_HalfDepthGuide; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; };
texture2D EFX_VL_HalfLight1Source < pooled = true; >
{ Width = (BUFFER_WIDTH + 1) / 2; Height = (BUFFER_HEIGHT + 1) / 2; Format = RGBA16F; };
sampler2D EFX_VL_HalfLight1SourcePoint
{ Texture = EFX_VL_HalfLight1Source; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; };
texture2D EFX_VL_HalfLight2Source < pooled = true; >
{ Width = (BUFFER_WIDTH + 1) / 2; Height = (BUFFER_HEIGHT + 1) / 2; Format = RGBA16F; };
sampler2D EFX_VL_HalfLight2SourcePoint
{ Texture = EFX_VL_HalfLight2Source; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; };
texture2D EFX_VL_HalfLight3Source < pooled = true; >
{ Width = (BUFFER_WIDTH + 1) / 2; Height = (BUFFER_HEIGHT + 1) / 2; Format = RGBA16F; };
sampler2D EFX_VL_HalfLight3SourcePoint
{ Texture = EFX_VL_HalfLight3Source; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; };
texture2D EFX_VL_QuarterDepthGuide < pooled = true; >
{ Width = (BUFFER_WIDTH + 3) / 4; Height = (BUFFER_HEIGHT + 3) / 4; Format = RGBA16F; };
sampler2D EFX_VL_QuarterDepthGuidePoint
{ Texture = EFX_VL_QuarterDepthGuide; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; };
texture2D EFX_VL_QuarterLight1Source < pooled = true; >
{ Width = (BUFFER_WIDTH + 3) / 4; Height = (BUFFER_HEIGHT + 3) / 4; Format = RGBA16F; };
sampler2D EFX_VL_QuarterLight1SourcePoint
{ Texture = EFX_VL_QuarterLight1Source; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; };
texture2D EFX_VL_QuarterLight2Source < pooled = true; >
{ Width = (BUFFER_WIDTH + 3) / 4; Height = (BUFFER_HEIGHT + 3) / 4; Format = RGBA16F; };
sampler2D EFX_VL_QuarterLight2SourcePoint
{ Texture = EFX_VL_QuarterLight2Source; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; };
texture2D EFX_VL_QuarterLight3Source < pooled = true; >
{ Width = (BUFFER_WIDTH + 3) / 4; Height = (BUFFER_HEIGHT + 3) / 4; Format = RGBA16F; };
sampler2D EFX_VL_QuarterLight3SourcePoint
{ Texture = EFX_VL_QuarterLight3Source; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; };

// ===========================================================================
// Motion-anchor integration textures: 3x1 RGBA16F, one texel per light.
// Texel N.xy accumulates the 2D motion-compensated screen offset (UV units)
// for light N+1 while it is Motion-Weighted; View/Screen anchors snap to 0.
// The pre-pass reads the history, writes the current state and a save pass
// copies it back (the suite's pivot-tracker ping-pong - a pass never samples
// its own render target).
// ===========================================================================
// RGBA32F: .z packs the positioning space (x4096) with the 11-bit frame
// tag (both exact in fp32; fp16 exact integers stop at 2048) and .a carries
// the epoch term of the suite-wide tag AND epoch freshness contract.
texture EFX_VL_AnchorTex < pooled = true; > { Width = 3; Height = 1; Format = RGBA32F; };
texture EFX_VL_AnchorHistTex { Width = 3; Height = 1; Format = RGBA32F; };
sampler2D EFX_VL_AnchorSampler { Texture = EFX_VL_AnchorTex; AddressU = Clamp; AddressV = Clamp; };
sampler2D EFX_VL_AnchorHistSampler { Texture = EFX_VL_AnchorHistTex; AddressU = Clamp; AddressV = Clamp; };

// Frame counter for the shared freshness-aware framework-active verdict (the
// same hidden framecount source every other EchelonFX effect declares; feeds
// EFX_Kernel_FrameworkActive, which validates the framework's per-frame
// freshness record so a framework disabled in the ReShade panel deactivates
// every framework-driven consumer path here too).
uniform int EFX_VL_FrameCount < source = "framecount"; hidden = true; >;

// ===========================================================================
// 1. Virtual Lights: Enable and Quality come first, followed by the shared
//    Atmospheric Perspective and Scene Luminance Adaptation controls, the
//    Camera Projection subgroup, and then the three per-light groups. There is
//    no global CA Visibility gate: each light's CA Visibility stays in that
//    light's Color Response subgroup as an additive contribution to the
//    centralized Chromatic Aberration fringe.
// ===========================================================================

uniform bool EFX_VL_Enable <
    ui_category = "Virtual Lights";
    ui_label = "Enable Virtual Lights";
    ui_tooltip =
        "Enables up to three independently configured screen-space\n"
        "lights with per-light position, intensity, color and animation.\n"
        "Depth-based visibility requires usable game depth; volumetric\n"
        "raymarching also gathers in-scattered scene light.";
 ui_category_closed = 1;> = false;

uniform int EFX_VL_Quality <
    ui_category = "Virtual Lights";
    ui_label = "Quality";
    ui_type = "combo";
    ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0";
    ui_tooltip =
        "Controls visibility-march and shaft-integration quality.\n"
        "March steps: Performance 4, Balanced 6, Quality 8,\n"
        "Ultra 12. Shaft taps: 9, 13, 17 and 21 respectively.\n"
        "Adaptive Sampling scales march steps only. Global follows\n"
        "Framework Quality; Balanced is the inactive fallback.";
> = 1;
uniform int EFX_VL_Resolution <
    ui_category = "Virtual Lights";
    ui_label = "Resolution";
    ui_type = "combo";
    ui_items = "Full\0Half\0Quarter\0Global\0";
    ui_tooltip =
        "Resolution of the three radial shaft source-integration\n"
        "fields. Only radial scene-source taps are reduced. Light\n"
        "cores, visibility, receiver-depth shaping, highlights,\n"
        "composition and temporal histories stay full resolution.\n"
        "Global follows Framework Resolution.\n";
    
> = 3;

// The two shared scene responses of the Volumetric Fog / Dust principles,
// carried by every EchelonFX volumetric lighting effect in the same primary-
// group position (directly after Quality, before the section headers):
// Atmospheric Perspective and Scene Luminance Adaptation. Both route through
// the shared EFX_VCore_ cores in Core/EchelonFX_HighlightCore.fxh and both default
// to 0 (bit-identical neutrality).

uniform float EFX_VL_AtmosphericPerspective <
    __UNIFORM_SLIDER_FLOAT1
    ui_category = "Virtual Lights";
    ui_label = "Atmospheric Perspective";
    ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_tooltip =
        "Depth-shaped scattering response: each light's luminous\n"
        "glow builds toward the far end of its own depth span - the\n"
        "aerial-perspective law, atmosphere accumulates with\n"
        "distance - so a light near the camera plane (little\n"
        "atmosphere crossed) keeps a subdued halo while a light\n"
        "deep in the scene carries the full glow.";
> = 0.0;

uniform float EFX_VL_SceneLuminanceAdaptation <
    __UNIFORM_SLIDER_FLOAT1
    ui_category = "Virtual Lights";
    ui_label = "Scene Luminance Adaptation";
    ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_tooltip =
        "How strongly the lights adapt to the scene's tone-mapped\n"
        "brightness (the shared core both Volumetric Fog and Dust\n"
        "consume): dark scenes carry dimmer virtual lights, bright\n"
        "scenes brighter (the lights quiet in the dark instead of\n"
        "glowing artificially).";
> = 0.0;

// Shared camera projection for all three virtual-light anchors and ray marches.
uniform int EFX_VL_CameraProjectionHeader < ui_type = "radio"; ui_category = "Virtual Lights"; ui_label = " "; ui_text = "\nVirtual Lights : Camera Projection"; ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below resolve the camera projection shared by all three\n"
        "virtual-light anchors and their visibility ray marches."; > = 0;
uniform int EFX_VL_FOVSource < ui_category = "Virtual Lights"; ui_label = "Camera Field of View Source"; ui_type = "combo"; ui_items = "Framework\0Custom\0"; ui_tooltip =
        "Selects the camera field-of-view source. Framework\n"
        "inherits the shared vertical field of view while the\n"
        "Framework is active; Custom uses the local Camera Field of\n"
        "View and Field of View Axis controls. If the Framework is\n"
        "inactive, the local values are used as the fallback."; > = 0;

uniform float EFX_VL_FieldOfView < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Lights"; ui_label = "Camera Field of View"; ui_min = 30.0; ui_max = 120.0; ui_step = 1.0; ui_tooltip =
        "Local camera field of view in degrees. Used when Camera\n"
        "Field of View Source is Custom, or when the Framework is\n"
        "inactive; otherwise the Framework vertical field of view\n"
        "is inherited."; > = 75.0;

uniform int EFX_VL_FieldOfViewAxis < ui_category = "Virtual Lights"; ui_label = "Field of View Axis"; ui_type = "combo"; ui_items = "Vertical\0Horizontal\0"; ui_tooltip =
        "Axis convention for the local Camera Field of View. Used\n"
        "when Camera Field of View Source is Custom, or when the\n"
        "Framework is inactive; the Framework field of view is\n"
        "always vertical."; > = 0;

// ===========================================================================

// ===========================================================================

// 2. Virtual Light 1 (one parent group per light: the enable toggle
//    first, then the Positioning / Lighting / Light Shafts / Highlights /
//    Color / Animations radio header sections inside the group. The Lighting
//    section runs spatial extent (Intensity, Light Size, Softness, Bloom
//    Radius), halo energy (Glow, Scattering), distance falloff, the scene
//    response chain and Surface Response last (it is applied last).

uniform bool  EFX_VL_Light1Enable       < ui_category = "Virtual Light 1"; ui_label = "Enable Virtual Light 1"; ui_tooltip =
        "Toggle the first virtual light source on or off. When off,\n"
        "the light's positioning, animation, illumination and\n"
        "occlusion march are all bypassed for this slot (no shader\n"
        "cost beyond the enable check), and its motion-anchor\n"
        "accumulator snaps to zero.";  ui_category_closed = 1;> = false;

uniform int EFX_VL_Light1PositioningHeader <
    ui_type = "radio"; ui_category = "Virtual Light 1"; ui_label = " "; ui_text = "\nVirtual Light 1 : Positioning";
    ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below configure positioning.";
> = 0;

uniform int   EFX_VL_Light1Space        < ui_category = "Virtual Light 1"; ui_label = "Positioning Space"; ui_type = "combo"; ui_items = "View Space (Camera-Relative)\0Motion-Weighted (Flow-Compensated)\0Screen Space (Display-Fixed)\0Receiver-Tangent (Depth + Normal)\0"; ui_tooltip =
        "View Space uses depth-proportional coordinates and cursor\n"
        "parallax. Motion-Weighted adds trusted Framework flow;\n"
        "Screen Space keeps a display-fixed base with 2D movement.\n"
        "Receiver-Tangent adds cursor parallax from a local normal\n"
        "reconstructed from ReShade depth; view-space stays dominant.\n"
        "This is not a world-space camera transform."; > = 0;

uniform float3 EFX_VL_Light1Position    < __UNIFORM_SLIDER_FLOAT3 ui_category = "Virtual Light 1"; ui_label = "Position"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Sets a light's X/Y position and normalized depth. The\n"
        "coordinate meaning depends on Positioning Space; animation\n"
        "offsets this base position. Depth values below 0.01 clamp\n"
        "to 0.01 (the nearest placement)."; > = float3(0.0, 0.0, 0.5);

uniform float EFX_VL_Light1Scale        < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Scale"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "Global spatial multiplier on the light's footprint: scales\n"
        "the Light Size core radius, the Bloom halo radius and the\n"
        "falloff reach together. 1.0 (the default) keeps the\n"
        "calibrated sizes; 0.25 = quarter-size footprint; 4 =\n"
        "quadruple."; > = 1.0;

uniform float EFX_VL_Light1CameraResponse < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Camera Movement Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Controls cursor/flow movement and depth-aware multi-baseline\n"
        "normal refinement for this light as one response. View uses\n"
        "cursor-plane parallax; Motion-Weighted uses confidence/speed-\n"
        "weighted flow; Screen Space shifts the display anchor; Receiver-\n"
        "Tangent combines flow with a local depth-derived surface normal.\n"
        "0 bypasses movement, refinement and mouse/motion sampling.\n"
        ""; > = 1.0;

uniform int EFX_VL_Light1LightHeader < ui_type = "radio"; ui_category = "Virtual Light 1"; ui_label = " "; ui_text = "\nVirtual Light 1 : Lighting"; ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below configure light response."; > = 0;

uniform float  EFX_VL_Light1Intensity   < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Intensity"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.01; ui_tooltip =
        "Controls the main core and local halo emission. 0 bypasses\n"
        "that contribution; Light Shafts and Highlights remain\n"
        "independently controlled by their own intensity settings."; > = 0.0;

uniform float  EFX_VL_Light1Size        < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Light Size"; ui_min = 0.0; ui_max = 0.5; ui_step = 0.01; ui_tooltip =
        "The light's core radius (the tight disc around the source\n"
        "point), in fractions of the screen's larger dimension and\n"
        "scaled by the Positioning Scale. 0 (the default) adds no\n"
        "hard core, so the light is the Bloom halo alone (raise\n"
        "Scattering Intensity above 0 for that halo to emit); 0.05\n"
        "= a small sun-like disc; 0.5 = a huge core."; > = 0.0;

uniform float  EFX_VL_Light1Softness    < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Softness"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "The light's edge softness (penumbra). 0 = hard edge; 1.0 =\n"
        "fully soft gradient. Controls the smoothstep transition at\n"
        "the glow's boundary (both the core disc and the bloom\n"
        "falloff)."; > = 0.5;

uniform float  EFX_VL_Light1Bloom       < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Bloom Radius"; ui_min = 0.0; ui_max = 0.5; ui_step = 0.01; ui_tooltip =
        "The light's bloom halo radius (the spatial extent of the\n"
        "wide scattered glow), in fractions of the screen's larger\n"
        "dimension and scaled by the Positioning Scale. The halo's\n"
        "ENERGY is the product of Scattering Intensity and Glow\n"
        "Intensity (its spatial extent is this radius alone)."; > = 0.15;
uniform float  EFX_VL_Light1Glow < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Glow Intensity"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip =
        "THIS light's independent GLOW control: the energy\n"
        "multiplier on the bloom halo (the direct bloom read around\n"
        "the source), decoupled from the volumetric in-scatter that\n"
        "Scattering Intensity also drives."; > = 1.0;
uniform float  EFX_VL_Light1Scattering          < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Scattering Intensity"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.01; ui_tooltip =
        "Strength of this light's scattered halo and volumetric\n"
        "in-scattering. 0 disables scattered radiance; higher\n"
        "values increase the glow. The source core is unaffected."; > = 0.0;

uniform float  EFX_VL_Light1Attenuation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Distance Attenuation"; ui_min = 0.0; ui_max = 8.0; ui_step = 0.05; ui_tooltip =
        "The inverse falloff of the light over its view-space\n"
        "distance to the shading pixel: the contribution divides by\n"
        "(1 + distance x Attenuation). 0 (the default) disables the\n"
        "falloff entirely (uniform glow); higher values make the\n"
        "light fall off realistically with scene distance, so\n"
        "nearby geometry receives most of the illumination."; > = 0.0;

uniform float  EFX_VL_Light1DepthPerception     < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Depth Perception"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "THIS light's depth-band attenuation (the Volumetric\n"
        "depth-perception principle): the light's contribution\n"
        "fades across pixels whose depth leaves the light's own Z\n"
        "plane, so a light resting on a background wall does not\n"
        "glow over foreground objects crossing it."; > = 0.0;
uniform float  EFX_VL_Light1Luminescence< __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Luminescence"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "How much the light responds to scene brightness (the\n"
        "scene-brightness reactivity). At 0 the light is\n"
        "independent of scene brightness; at 1.0 the light's\n"
        "contribution is boosted where the scene is bright (the\n"
        "light glows brighter against illuminated scene areas)."; > = 0.0;

uniform float  EFX_VL_Light1BrightnessThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Brightness Threshold"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip =
        "THIS light's scene luminance threshold above which its\n"
        "luminescence response activates. Scene pixels brighter\n"
        "than this threshold drive this light's Luminescence\n"
        "response (its contribution is boosted where the scene is\n"
        "bright, creating the reactive glow). Each light resolves\n"
        "its own gate through the shared BrightnessGate core. 0.65\n"
        "is the balanced default. The gate feeds the Luminescence\n"
        "and Ambient Response channels; it has no effect while\n"
        "both are 0."; > = 0.65;

uniform float  EFX_VL_Light1LuminanceResponse   < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Luminance Response"; ui_min = 0.0; ui_max = 3.0; ui_step = 0.01; ui_tooltip =
        "Multiplier on this light's scene-brightness-driven\n"
        "illumination boost (the Ambient Response channel). 0\n"
        "removes the boost; 1.0 is unit response; 1.2 is the shared\n"
        "default. It has no effect while Ambient Response is 0\n"
        "(Luminescence has its own response scale)."; > = 1.2;
uniform float  EFX_VL_Light1AmbientResponse     < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Ambient Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "How much the scene's overall ambient brightness lifts THIS\n"
        "light's baseline intensity. At 0 the light is at its raw\n"
        "intensity; at 1.0 the light receives up to double\n"
        "intensity in the brightest scene regions (the scene's\n"
        "ambient brightness amplifies the glow). This light's\n"
        "brightness reactivity, distinct from its Luminescence\n"
        "slider."; > = 0.0;

uniform float  EFX_VL_Light1LightingContrast < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Lighting Contrast"; ui_min = 0.25; ui_max = 2.0; ui_step = 0.05; ui_tooltip =
        "Shapes THIS light's scene-driven response after its\n"
        "Brightness Threshold gate. Below 1 flattens the response;\n"
        "above 1 makes bright regions contribute more strongly and\n"
        "dim regions less. The light's base emission and spatial\n"
        "falloff are unaffected. 1.0 preserves the current lighting\n"
        "response."; > = 1.0;

uniform int EFX_VL_Light1LightingCurve < ui_category = "Virtual Light 1"; ui_label = "Lighting Response Curve"; ui_type = "combo"; ui_items = "Direct Contrast\0Smooth S-Curve\0Rational S-Curve\0"; ui_tooltip =
        "Direct Contrast keeps the linear transfer. Smooth S-Curve\n"
        "uses a cubic transition; Rational S-Curve provides stronger\n"
        "midtone separation. Curve choice 0 keeps the direct transfer.\n"
        ""; > = 0;
uniform float EFX_VL_Light1ContrastPivotOffset < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Contrast Pivot Offset"; ui_min = -0.25; ui_max = 0.25; ui_step = 0.01; ui_tooltip =
        "Moves the existing 0.5 contrast pivot within a bounded range.\n"
        "Negative values move it toward shadows; positive values move\n"
        "it toward highlights. 0 preserves the original pivot.\n"
        ""; > = 0.0;

uniform float  EFX_VL_Light1Anisotropy          < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Anisotropy"; ui_min = -0.85; ui_max = 0.85; ui_step = 0.01; ui_tooltip =
        "THIS light's Henyey-Greenstein phase function asymmetry,\n"
        "routed through the shared phase-response core (the same\n"
        "law the Volumetric Fog and Dust consumers use). Positive\n"
        "values produce forward-scattering (the glow concentrates\n"
        "in the direction of bright scene content); negative values\n"
        "back-scatter; 0 (the default) is isotropic and costs\n"
        "nothing."; > = 0.0;
uniform float  EFX_VL_Light1SurfaceResponse < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Surface Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Controls how light color interacts with the receiving\n"
        "surface. Higher values tint the light toward the surface\n"
        "color while keeping its energy bounded."; > = 0.0;

// --- Virtual Light 1: Light Shafts ----------------------------
uniform int EFX_VL_Light1ShaftsHeader < ui_type = "radio"; ui_category = "Virtual Light 1"; ui_label = " "; ui_text = "\nVirtual Light 1 : Light Shafts"; ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below configure this light's radial shafts."; > = 0;

uniform float EFX_VL_Light1ShaftsIntensity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Shaft Intensity"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip =
        "Scales shaft radiance independently of this light's core\n"
        "and bloom. 0 disables shaft sampling."; > = 0.0;
uniform int EFX_VL_Light1ShaftsSourceMode < ui_category = "Virtual Light 1"; ui_label = "Shaft Source Mode"; ui_type = "combo"; ui_items = "Light Position\0Manual Screen Position\0"; ui_tooltip =
        "Use this light's animated anchor or a manual screen\n"
        "coordinate as the shaft source. The light core is unchanged."; > = 0;
uniform float EFX_VL_Light1ShaftsManualX < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Manual Shaft Source X"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.001; ui_tooltip =
        "Horizontal normalized coordinate for Manual Screen\n"
        "Position. 0 is left; 1 is right."; > = 0.5;
uniform float EFX_VL_Light1ShaftsManualY < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Manual Shaft Source Y"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.001; ui_tooltip =
        "Vertical normalized coordinate for Manual Screen\n"
        "Position. 0 is top; 1 is bottom."; > = 0.5;
uniform float EFX_VL_Light1ShaftsTrackingStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Shaft Tracking Strength"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip =
        "Scales this light's shaft rays independently of Shaft\n"
        "Intensity. 0 skips shaft source and ray sampling."; > = 1.0;
uniform float EFX_VL_Light1ShaftsTrackingStability < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Shaft Tracking Stability"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Biases the source gather toward the selected light anchor.\n"
        "0 disables the stability prior; it also needs Shaft\n"
        "Tracking Radius above 0 to engage."; > = 0.0;
uniform float EFX_VL_Light1ShaftsTrackingRadius < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Shaft Tracking Radius"; ui_min = 0.0; ui_max = 160.0; ui_step = 1.0; ui_tooltip =
        "Pixel radius of the source-tracking prior. 0 disables\n"
        "the radius weighting; it also needs Shaft Tracking\n"
        "Stability above 0 to engage."; > = 0.0;
uniform float EFX_VL_Light1ShaftsTrackingSmoothing < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Shaft Tracking Smoothing"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Softens the spatial tracking falloff around the source.\n"
        "0 uses the unsmoothed prior; no temporal history is used."; > = 0.0;
uniform float EFX_VL_Light1ShaftsReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Shaft Reach"; ui_min = 0.1; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Fraction of the screen-space path integrated from source\n"
        "toward the receiver. Higher values extend beams farther."; > = 0.65;
uniform float EFX_VL_Light1ShaftsCurve < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Shaft Curve"; ui_min = -4.0; ui_max = 4.0; ui_step = 0.1; ui_tooltip =
        "Shapes shaft contrast in stops. 0 is linear; positive\n"
        "values sharpen beams and negative values soften them."; > = 1.0;
uniform float EFX_VL_Light1ShaftsAnisotropy < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Shaft Anisotropy"; ui_min = -0.8; ui_max = 0.8; ui_step = 0.01; ui_tooltip =
        "Henyey-Greenstein phase bias for this light's shafts.\n"
        "Positive values favour forward scattering; negative\n"
        "values favour back-scattering; 0 is isotropic."; > = 0.0;
uniform bool EFX_VL_Light1ShaftsBrightPass < ui_category = "Virtual Light 1"; ui_label = "Bright-Source Extraction"; ui_tooltip =
        "Extracts bright radiance before integration. Disable to\n"
        "smear broader scene content toward the light."; > = true;
uniform float EFX_VL_Light1ShaftsThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Source Threshold"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.01; ui_tooltip =
        "Minimum scene luminance retained by the bright pass.\n"
        "Higher values isolate intense emitters."; > = 0.75;
uniform float EFX_VL_Light1ShaftsSoftKnee < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Source Soft Knee"; ui_min = 0.001; ui_max = 2.0; ui_step = 0.01; ui_tooltip =
        "Softens the bright-pass transition to reduce source\n"
        "popping as scene exposure changes."; > = 0.35;
uniform float EFX_VL_Light1ShaftsNearDepthFloor < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Shaft Near-Depth Floor"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Suppresses the complete radial shaft field on pixels nearer\n"
        "than this normalized linear-depth floor. 0 disables it."; > = 0.0;
uniform float EFX_VL_Light1ShaftsExtinction < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Shaft Extinction"; ui_min = 0.0; ui_max = 8.0; ui_step = 0.01; ui_tooltip =
        "Beer-Lambert attenuation along the reconstructed path.\n"
        "0 disables distance extinction."; > = 0.5;

uniform int EFX_VL_Light1HighlightsHeader < ui_type = "radio"; ui_category = "Virtual Light 1"; ui_label = " "; ui_text = "\nVirtual Light 1 : Highlights"; ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below configure highlights."; > = 0;

uniform float  EFX_VL_Light1Highlights      < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Highlights"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Creates HIGHLIGHTS on objects blocking THIS light's rays\n"
        "(the streaks that wrap around an occluder's silhouette).\n"
        "The light sits at its scene position; scene objects\n"
        "occlude it and its glow passes AROUND the occluder's\n"
        "silhouette as a halo."; > = 0.0;

uniform float  EFX_VL_Light1HighlightThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Highlight Threshold"; ui_min = 0.0; ui_max = 0.95; ui_step = 0.01; ui_tooltip =
        "Minimum brightness of THIS light's resolved field required\n"
        "for its occluder-edge highlight enhancement. Independent\n"
        "of Highlights (the boost intensity), the light's base\n"
        "Intensity and the scene Brightness Threshold (the separate\n"
        "luminescence gate). 0 disables threshold qualification and\n"
        "preserves the existing highlight result."; > = 0.0;

uniform float  EFX_VL_Light1HighlightSpread < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Edge Detection Radius"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Scales the depth-edge detection footprint from one to three\n"
        "full-resolution pixels. Larger values detect broader\n"
        "silhouettes; this is a screen-space radius."; > = 0.0;

uniform float  EFX_VL_Light1HighlightScattering < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Edge Feathering"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Feathers the detected edge response into the light field.\n"
        "This changes the intensity ramp, not the depth-sampling\n"
        "radius."; > = 0.0;

uniform float  EFX_VL_Light1HighlightThickness < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Edge Band Thickness"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Dilates THIS light's edge band outward from the\n"
        "occluder's silhouette: a wider depth-edge cross is max'd\n"
        "into the base response, extending the band up to 3x while\n"
        "preserving the original narrow edge."; > = 0.0;

uniform float  EFX_VL_Light1HighlightOcclusion < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Edge Side Bias"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Selects the receiving side: 0 favors the far/background\n"
        "side, 0.5 keeps both sides, and 1 favors the near/occluder\n"
        "side."; > = 0.5;

uniform float  EFX_VL_Light1HighlightGloss < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Edge Concentration"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Concentrates the detected edge response. 0 broadens the\n"
        "response, 0.5 is linear, and 1 concentrates energy near\n"
        "the strongest detected depth edges."; > = 0.5;

uniform float  EFX_VL_Light1HighlightBloom < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Secondary Edge Glow"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Controls a separate, wide depth-edge glow around the main\n"
        "band. It can remain visible when Highlights is 0; this is\n"
        "not a screen-wide optical bloom pass."; > = 0.0;

uniform float  EFX_VL_Light1HighlightBlur < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Edge Softening"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Softens the base depth-edge response with diagonal samples.\n"
        "The separate Thickness contribution is retained while the\n"
        "base edge is softened."; > = 0.0;

uniform float  EFX_VL_Light1HighlightDepthBias < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Highlight Depth Bias"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "The depth where THIS light's highlight suppression begins\n"
        "(normalized linearized depth): highlights ride at full\n"
        "strength up to this depth and fade beyond it. 0.0 (the\n"
        "default) starts the fade from the camera plane; higher\n"
        "values extend the full-strength highlight band deeper into\n"
        "the scene before the fade begins."; > = 0.0;

uniform float  EFX_VL_Light1HighlightFalloff < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Highlight Depth Falloff"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip =
        "The span of THIS light's highlight fade, measured from the\n"
        "Highlight Depth Bias above: the suppression is a\n"
        "smoothstep from (bias) to (bias + falloff), so the\n"
        "highlights fade to zero over exactly this depth span."; > = 1.0;

uniform float EFX_VL_Light1HighlightDepthSensitivity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Edge Depth Noise Rejection"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Rejects small depth-gradient changes relative to receiver\n"
        "depth. Higher values suppress quantization noise on flat\n"
        "surfaces; 0 preserves the full measured response."; > = 0.25;

uniform float EFX_VL_Light1HighlightSurfaceResponse < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Light-Facing Surface Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Weights edge highlights by the depth-reconstructed surface\n"
        "normal facing THIS light. 0 disables normal reconstruction;\n"
        "higher values favor surfaces facing the emitter."; > = 0.0;

uniform int EFX_VL_Light1ColorHeader < ui_type = "radio"; ui_category = "Virtual Light 1"; ui_label = " "; ui_text = "\nVirtual Light 1 : Color"; ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below configure color response."; > = 0;

uniform int EFX_VL_Light1ColorPreset < ui_category = "Virtual Light 1"; ui_label = "Color Preset"; ui_type = "combo"; ui_items = "Natural\0Chroma\0Chromaticity Luma\0Luminance Hue\0Source\0Custom\0"; ui_tooltip =
        "Natural, Chroma, Chromaticity Luma, Luminance Hue, Source,\n"
        "Custom. Natural is the default. The hybrid modes use this\n"
        "light's Color control as the palette anchor."; > = 0;

uniform float3 EFX_VL_Light1Color       < ui_category = "Virtual Light 1"; ui_label = "Color"; ui_type = "color"; ui_tooltip =
        "The light's emitted color tint, in linear RGB (0-1 per\n"
        "channel). Multiplied with the Intensity and the glow\n"
        "falloff to produce the final emitted color. Used when this\n"
        "light's Color Preset is Custom; the default matches this\n"
        "light's Natural preset, so Custom starts exactly where\n"
        "Natural is."; > = float3(1.0, 0.85, 0.6);

uniform float  EFX_VL_Light1ColorAdaptation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Color Adaptation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "THIS light's chroma adaptation: progressively couples the\n"
        "light's emission color toward the scene's dominant\n"
        "light-source chromaticity (the shared 8-tap\n"
        "luminance-weighted ring estimate, fetched once per pixel\n"
        "for all three lights), keeping the emission's own\n"
        "luminance - warm scene light warms the glow, cool light\n"
        "cools it."; > = 0.0;

uniform float  EFX_VL_Light1ColorScattering      < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Color Scattering"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "THIS light's luminance-driven scattering tint: drives\n"
        "the light's emitted field brightness with the local scene\n"
        "luminance while keeping its chroma offsets - bright scene\n"
        "sources genuinely tint this light's glow around them (the\n"
        "Volumetric Fog scattering law, routed through the shared\n"
        "ScatteringTint core)."; > = 0.0;

uniform float  EFX_VL_Light1AmbientColorResponse < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Ambient Color Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Blends THIS light's emitted field toward a bounded\n"
        "wide-radius ambient estimate of the environment (the\n"
        "shared AmbientColor core - a fixed-radius 9-tap\n"
        "pixel-isotropic ring around the pixel, fetched once per\n"
        "frame-pixel for all three lights): the light inherits the\n"
        "environment's chroma and illumination."; > = 0.0;

uniform float EFX_VL_Light1AtmosphericTint < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Atmospheric Tint"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "THIS light's aerial-perspective color drift: progressively\n"
        "shifts its emitted color toward the shared atmospheric\n"
        "palette with depth, without changing its luminance.\n"
        "Independent of Atmospheric Perspective, which shapes the\n"
        "light's scattering intensity. 0 (the default) keeps the\n"
        "emitted color unchanged."; > = 0.0;

uniform float  EFX_VL_Light1Saturation           < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Saturation"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip =
        "Chroma shaping of THIS light's emitted field: 1.0 (the\n"
        "default) is exactly neutral; below 1.0 the light\n"
        "desaturates toward its own luma (cinematic aerial\n"
        "perspective); above 1.0 the chroma is exaggerated for\n"
        "stylized atmospheres. Brightness stays constant (the luma\n"
        "pivot)."; > = 1.0;

uniform float  EFX_VL_Light1CAVisibility < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "CA Visibility"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "THIS light's additive chromatic-aberration enhancement,\n"
        "active while Override Chromatic Aberration is enabled (the\n"
        "same per-feature CA Visibility pattern as the Adaptive\n"
        "Lens Sprite / Anamorphic / Vignette sliders)."; > = 0.0;

uniform int EFX_VL_Light1AnimHeader < ui_type = "radio"; ui_category = "Virtual Light 1"; ui_label = " "; ui_text = "\nVirtual Light 1 : Animations"; ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below configure animation."; > = 0;

uniform int    EFX_VL_Light1AnimMode    < ui_category = "Virtual Light 1"; ui_label = "Animation"; ui_type = "combo"; ui_items = "Static\0Orbit\0Drift\0Pulse\0Drift + Turbulence\0Drift + Gusts\0Drift + Turbulence + Gusts\0"; ui_tooltip =
        "Sets a light's movement mode: Static, Orbit, Drift, Pulse,\n"
        "or a combined Drift mode with turbulence and gusts."; > = 0;

uniform float  EFX_VL_Light1AnimSpeed   < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Anim Speed"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip =
        "The animation speed multiplier for the selected movement\n"
        "mode (and the shared turbulence/gust envelopes)."; > = 0.3;

uniform float  EFX_VL_Light1AnimStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Motion Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Scales the amplitude of the selected movement mode (the\n"
        "orbit radius, the drift reach, the turbulence displacement\n"
        "and the Pulse intensity modulation alike - the pulse\n"
        "envelope rides this strength). 1.0 (the default) keeps the\n"
        "calibrated amplitudes; 0 collapses the movement AND the\n"
        "pulse to a static, constant-intensity anchor."; > = 1.0;

uniform float EFX_VL_Light1Turbulence <
    __UNIFORM_SLIDER_FLOAT1
    ui_category = "Virtual Light 1";
    ui_label = "Turbulence";
    ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_tooltip =
        "THIS light's turbulence envelope (the Volumetric Dust\n"
        "motion model): a value-noise flow field displaces the\n"
        "animated light path, so the movement reads as organic air\n"
        "response instead of a pure Lissajous curve. Consumed by\n"
        "this light's Drift + Turbulence and Drift + Turbulence +\n"
        "Gusts animation modes; scaled by its Motion Strength.";
> = 0.35;

uniform float EFX_VL_Light1Gusts <
    __UNIFORM_SLIDER_FLOAT1
    ui_category = "Virtual Light 1";
    ui_label = "Gusts";
    ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_tooltip =
        "THIS light's gust envelope (the Volumetric Dust motion\n"
        "model): periodic wind surges lift the light's intensity\n"
        "and push its drift direction in believable pulses.\n"
        "Consumed by this light's Drift + Gusts and Drift +\n"
        "Turbulence + Gusts animation modes; scaled by its Motion\n"
        "Strength.";
> = 0.3;

// Light Shafts, Highlights, Color and Animations follow the Lighting section;
// the shared color-atmosphere controls use the same order as Volumetric Fog
// and Dust. CA Visibility enhances the base fringe only where this light
// contributes and is fully bypassed at zero. Highlights defaults to zero.

// ===========================================================================
// 3. Virtual Light 2 (one parent group per light: the enable toggle
//    first, then the Positioning / Lighting / Color / Animation radio header
//    sections inside the group)
// ===========================================================================

uniform bool  EFX_VL_Light2Enable       < ui_category = "Virtual Light 2"; ui_label = "Enable Virtual Light 2"; ui_tooltip =
        "Toggle the second virtual light source on or off. When\n"
        "off, the light's positioning, animation, illumination and\n"
        "occlusion march are all bypassed for this slot (no shader\n"
        "cost beyond the enable check), and its motion-anchor\n"
        "accumulator snaps to zero.";  ui_category_closed = 1;> = false;

uniform int EFX_VL_Light2PositioningHeader <
    ui_type = "radio"; ui_category = "Virtual Light 2"; ui_label = " "; ui_text = "\nVirtual Light 2 : Positioning";
    ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below configure positioning.";
> = 0;

uniform int   EFX_VL_Light2Space        < ui_category = "Virtual Light 2"; ui_label = "Positioning Space"; ui_type = "combo"; ui_items = "View Space (Camera-Relative)\0Motion-Weighted (Flow-Compensated)\0Screen Space (Display-Fixed)\0Receiver-Tangent (Depth + Normal)\0"; ui_tooltip =
        "View Space uses depth-proportional coordinates and cursor\n"
        "parallax. Motion-Weighted adds trusted Framework flow;\n"
        "Screen Space keeps a display-fixed base with 2D movement.\n"
        "Receiver-Tangent adds cursor parallax from a local normal\n"
        "reconstructed from ReShade depth; view-space stays dominant.\n"
        "This is not a world-space camera transform."; > = 0;

uniform float3 EFX_VL_Light2Position    < __UNIFORM_SLIDER_FLOAT3 ui_category = "Virtual Light 2"; ui_label = "Position"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Sets a light's X/Y position and normalized depth. The\n"
        "coordinate meaning depends on Positioning Space; animation\n"
        "offsets this base position. Depth values below 0.01 clamp\n"
        "to 0.01 (the nearest placement)."; > = float3(-0.4, 0.3, 0.6);

uniform float EFX_VL_Light2Scale        < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Scale"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "Global spatial multiplier on the light's footprint: scales\n"
        "the Light Size core radius, the Bloom halo radius and the\n"
        "falloff reach together. 1.0 (the default) keeps the\n"
        "calibrated sizes; 0.25 = quarter-size footprint; 4 =\n"
        "quadruple."; > = 1.0;

uniform float EFX_VL_Light2CameraResponse < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Camera Movement Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Controls cursor/flow movement and depth-aware multi-baseline\n"
        "normal refinement for this light as one response. View uses\n"
        "cursor-plane parallax; Motion-Weighted uses confidence/speed-\n"
        "weighted flow; Screen Space shifts the display anchor; Receiver-\n"
        "Tangent combines flow with a local depth-derived surface normal.\n"
        "0 bypasses movement, refinement and mouse/motion sampling.\n"
        ""; > = 1.0;

uniform int EFX_VL_Light2LightHeader < ui_type = "radio"; ui_category = "Virtual Light 2"; ui_label = " "; ui_text = "\nVirtual Light 2 : Lighting"; ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below configure light response."; > = 0;

uniform float  EFX_VL_Light2Intensity   < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Intensity"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.01; ui_tooltip =
        "Controls the main core and local halo emission. 0 bypasses\n"
        "that contribution; Light Shafts and Highlights remain\n"
        "independently controlled by their own intensity settings."; > = 0.0;

uniform float  EFX_VL_Light2Size        < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Light Size"; ui_min = 0.0; ui_max = 0.5; ui_step = 0.01; ui_tooltip =
        "The light's core radius (the tight disc around the source\n"
        "point), in fractions of the screen's larger dimension and\n"
        "scaled by the Positioning Scale. 0 (the default) adds no\n"
        "hard core, so the light is the Bloom halo alone (raise\n"
        "Scattering Intensity above 0 for that halo to emit); 0.05\n"
        "= a small sun-like disc; 0.5 = a huge core."; > = 0.0;

uniform float  EFX_VL_Light2Softness    < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Softness"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "The light's edge softness (penumbra). 0 = hard edge; 1.0 =\n"
        "fully soft gradient. Controls the smoothstep transition at\n"
        "the glow's boundary (both the core disc and the bloom\n"
        "falloff)."; > = 0.5;

uniform float  EFX_VL_Light2Bloom       < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Bloom Radius"; ui_min = 0.0; ui_max = 0.5; ui_step = 0.01; ui_tooltip =
        "The light's bloom halo radius (the spatial extent of the\n"
        "wide scattered glow), in fractions of the screen's larger\n"
        "dimension and scaled by the Positioning Scale. The halo's\n"
        "ENERGY is the product of Scattering Intensity and Glow\n"
        "Intensity (its spatial extent is this radius alone)."; > = 0.15;
uniform float  EFX_VL_Light2Glow < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Glow Intensity"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip =
        "THIS light's independent GLOW control: the energy\n"
        "multiplier on the bloom halo (the direct bloom read around\n"
        "the source), decoupled from the volumetric in-scatter that\n"
        "Scattering Intensity also drives."; > = 1.0;
uniform float  EFX_VL_Light2Scattering          < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Scattering Intensity"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.01; ui_tooltip =
        "Strength of this light's scattered halo and volumetric\n"
        "in-scattering. 0 disables scattered radiance; higher\n"
        "values increase the glow. The source core is unaffected."; > = 0.0;

uniform float  EFX_VL_Light2Attenuation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Distance Attenuation"; ui_min = 0.0; ui_max = 8.0; ui_step = 0.05; ui_tooltip =
        "The inverse falloff of the light over its view-space\n"
        "distance to the shading pixel: the contribution divides by\n"
        "(1 + distance x Attenuation). 0 (the default) disables the\n"
        "falloff entirely (uniform glow); higher values make the\n"
        "light fall off realistically with scene distance, so\n"
        "nearby geometry receives most of the illumination."; > = 0.0;

uniform float  EFX_VL_Light2DepthPerception     < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Depth Perception"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "THIS light's depth-band attenuation (the Volumetric\n"
        "depth-perception principle): the light's contribution\n"
        "fades across pixels whose depth leaves the light's own Z\n"
        "plane, so a light resting on a background wall does not\n"
        "glow over foreground objects crossing it."; > = 0.0;
uniform float  EFX_VL_Light2Luminescence< __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Luminescence"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "How much the light responds to scene brightness (the\n"
        "scene-brightness reactivity). At 0 the light is\n"
        "independent of scene brightness; at 1.0 the light's\n"
        "contribution is boosted where the scene is bright (the\n"
        "light glows brighter against illuminated scene areas)."; > = 0.0;

uniform float  EFX_VL_Light2BrightnessThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Brightness Threshold"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip =
        "THIS light's scene luminance threshold above which its\n"
        "luminescence response activates. Scene pixels brighter\n"
        "than this threshold drive this light's Luminescence\n"
        "response (its contribution is boosted where the scene is\n"
        "bright, creating the reactive glow). Each light resolves\n"
        "its own gate through the shared BrightnessGate core. 0.65\n"
        "is the balanced default. The gate feeds the Luminescence\n"
        "and Ambient Response channels; it has no effect while\n"
        "both are 0."; > = 0.65;

uniform float  EFX_VL_Light2LuminanceResponse   < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Luminance Response"; ui_min = 0.0; ui_max = 3.0; ui_step = 0.01; ui_tooltip =
        "Multiplier on this light's scene-brightness-driven\n"
        "illumination boost (the Ambient Response channel). 0\n"
        "removes the boost; 1.0 is unit response; 1.2 is the shared\n"
        "default. It has no effect while Ambient Response is 0\n"
        "(Luminescence has its own response scale)."; > = 1.2;
uniform float  EFX_VL_Light2AmbientResponse     < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Ambient Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "How much the scene's overall ambient brightness lifts THIS\n"
        "light's baseline intensity. At 0 the light is at its raw\n"
        "intensity; at 1.0 the light receives up to double\n"
        "intensity in the brightest scene regions (the scene's\n"
        "ambient brightness amplifies the glow). This light's\n"
        "brightness reactivity, distinct from its Luminescence\n"
        "slider."; > = 0.0;

uniform float  EFX_VL_Light2LightingContrast < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Lighting Contrast"; ui_min = 0.25; ui_max = 2.0; ui_step = 0.05; ui_tooltip =
        "Shapes THIS light's scene-driven response after its\n"
        "Brightness Threshold gate. Below 1 flattens the response;\n"
        "above 1 makes bright regions contribute more strongly and\n"
        "dim regions less. The light's base emission and spatial\n"
        "falloff are unaffected. 1.0 preserves the current lighting\n"
        "response."; > = 1.0;

uniform int EFX_VL_Light2LightingCurve < ui_category = "Virtual Light 2"; ui_label = "Lighting Response Curve"; ui_type = "combo"; ui_items = "Direct Contrast\0Smooth S-Curve\0Rational S-Curve\0"; ui_tooltip =
        "Direct Contrast keeps the linear transfer. Smooth S-Curve\n"
        "uses a cubic transition; Rational S-Curve provides stronger\n"
        "midtone separation. Curve choice 0 keeps the direct transfer.\n"
        ""; > = 0;
uniform float EFX_VL_Light2ContrastPivotOffset < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Contrast Pivot Offset"; ui_min = -0.25; ui_max = 0.25; ui_step = 0.01; ui_tooltip =
        "Moves the existing 0.5 contrast pivot within a bounded range.\n"
        "Negative values move it toward shadows; positive values move\n"
        "it toward highlights. 0 preserves the original pivot.\n"
        ""; > = 0.0;

uniform float  EFX_VL_Light2Anisotropy          < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Anisotropy"; ui_min = -0.85; ui_max = 0.85; ui_step = 0.01; ui_tooltip =
        "THIS light's Henyey-Greenstein phase function asymmetry,\n"
        "routed through the shared phase-response core (the same\n"
        "law the Volumetric Fog and Dust consumers use). Positive\n"
        "values produce forward-scattering (the glow concentrates\n"
        "in the direction of bright scene content); negative values\n"
        "back-scatter; 0 (the default) is isotropic and costs\n"
        "nothing."; > = 0.0;
uniform float  EFX_VL_Light2SurfaceResponse < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Surface Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Controls how light color interacts with the receiving\n"
        "surface. Higher values tint the light toward the surface\n"
        "color while keeping its energy bounded."; > = 0.0;

// --- Virtual Light 2: Light Shafts ----------------------------
uniform int EFX_VL_Light2ShaftsHeader < ui_type = "radio"; ui_category = "Virtual Light 2"; ui_label = " "; ui_text = "\nVirtual Light 2 : Light Shafts"; ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below configure this light's radial shafts."; > = 0;

uniform float EFX_VL_Light2ShaftsIntensity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Shaft Intensity"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip =
        "Scales shaft radiance independently of this light's core\n"
        "and bloom. 0 disables shaft sampling."; > = 0.0;
uniform int EFX_VL_Light2ShaftsSourceMode < ui_category = "Virtual Light 2"; ui_label = "Shaft Source Mode"; ui_type = "combo"; ui_items = "Light Position\0Manual Screen Position\0"; ui_tooltip =
        "Use this light's animated anchor or a manual screen\n"
        "coordinate as the shaft source. The light core is unchanged."; > = 0;
uniform float EFX_VL_Light2ShaftsManualX < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Manual Shaft Source X"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.001; ui_tooltip =
        "Horizontal normalized coordinate for Manual Screen\n"
        "Position. 0 is left; 1 is right."; > = 0.5;
uniform float EFX_VL_Light2ShaftsManualY < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Manual Shaft Source Y"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.001; ui_tooltip =
        "Vertical normalized coordinate for Manual Screen\n"
        "Position. 0 is top; 1 is bottom."; > = 0.5;
uniform float EFX_VL_Light2ShaftsTrackingStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Shaft Tracking Strength"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip =
        "Scales this light's shaft rays independently of Shaft\n"
        "Intensity. 0 skips shaft source and ray sampling."; > = 1.0;
uniform float EFX_VL_Light2ShaftsTrackingStability < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Shaft Tracking Stability"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Biases the source gather toward the selected light anchor.\n"
        "0 disables the stability prior; it also needs Shaft\n"
        "Tracking Radius above 0 to engage."; > = 0.0;
uniform float EFX_VL_Light2ShaftsTrackingRadius < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Shaft Tracking Radius"; ui_min = 0.0; ui_max = 160.0; ui_step = 1.0; ui_tooltip =
        "Pixel radius of the source-tracking prior. 0 disables\n"
        "the radius weighting; it also needs Shaft Tracking\n"
        "Stability above 0 to engage."; > = 0.0;
uniform float EFX_VL_Light2ShaftsTrackingSmoothing < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Shaft Tracking Smoothing"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Softens the spatial tracking falloff around the source.\n"
        "0 uses the unsmoothed prior; no temporal history is used."; > = 0.0;
uniform float EFX_VL_Light2ShaftsReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Shaft Reach"; ui_min = 0.1; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Fraction of the screen-space path integrated from source\n"
        "toward the receiver. Higher values extend beams farther."; > = 0.65;
uniform float EFX_VL_Light2ShaftsCurve < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Shaft Curve"; ui_min = -4.0; ui_max = 4.0; ui_step = 0.1; ui_tooltip =
        "Shapes shaft contrast in stops. 0 is linear; positive\n"
        "values sharpen beams and negative values soften them."; > = 1.0;
uniform float EFX_VL_Light2ShaftsAnisotropy < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Shaft Anisotropy"; ui_min = -0.8; ui_max = 0.8; ui_step = 0.01; ui_tooltip =
        "Henyey-Greenstein phase bias for this light's shafts.\n"
        "Positive values favour forward scattering; negative\n"
        "values favour back-scattering; 0 is isotropic."; > = 0.0;
uniform bool EFX_VL_Light2ShaftsBrightPass < ui_category = "Virtual Light 2"; ui_label = "Bright-Source Extraction"; ui_tooltip =
        "Extracts bright radiance before integration. Disable to\n"
        "smear broader scene content toward the light."; > = true;
uniform float EFX_VL_Light2ShaftsThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Source Threshold"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.01; ui_tooltip =
        "Minimum scene luminance retained by the bright pass.\n"
        "Higher values isolate intense emitters."; > = 0.75;
uniform float EFX_VL_Light2ShaftsSoftKnee < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Source Soft Knee"; ui_min = 0.001; ui_max = 2.0; ui_step = 0.01; ui_tooltip =
        "Softens the bright-pass transition to reduce source\n"
        "popping as scene exposure changes."; > = 0.35;
uniform float EFX_VL_Light2ShaftsNearDepthFloor < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Shaft Near-Depth Floor"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Suppresses the complete radial shaft field on pixels nearer\n"
        "than this normalized linear-depth floor. 0 disables it."; > = 0.0;
uniform float EFX_VL_Light2ShaftsExtinction < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Shaft Extinction"; ui_min = 0.0; ui_max = 8.0; ui_step = 0.01; ui_tooltip =
        "Beer-Lambert attenuation along the reconstructed path.\n"
        "0 disables distance extinction."; > = 0.5;

uniform int EFX_VL_Light2HighlightsHeader < ui_type = "radio"; ui_category = "Virtual Light 2"; ui_label = " "; ui_text = "\nVirtual Light 2 : Highlights"; ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below configure highlights."; > = 0;

uniform float  EFX_VL_Light2Highlights      < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Highlights"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Creates HIGHLIGHTS on objects blocking THIS light's rays\n"
        "(the streaks that wrap around an occluder's silhouette).\n"
        "The light sits at its scene position; scene objects\n"
        "occlude it and its glow passes AROUND the occluder's\n"
        "silhouette as a halo."; > = 0.0;

uniform float  EFX_VL_Light2HighlightThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Highlight Threshold"; ui_min = 0.0; ui_max = 0.95; ui_step = 0.01; ui_tooltip =
        "Minimum brightness of THIS light's resolved field required\n"
        "for its occluder-edge highlight enhancement. Independent\n"
        "of Highlights (the boost intensity), the light's base\n"
        "Intensity and the scene Brightness Threshold (the separate\n"
        "luminescence gate). 0 disables threshold qualification and\n"
        "preserves the existing highlight result."; > = 0.0;

uniform float  EFX_VL_Light2HighlightSpread < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Edge Detection Radius"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Scales the depth-edge detection footprint from one to three\n"
        "full-resolution pixels. Larger values detect broader\n"
        "silhouettes; this is a screen-space radius."; > = 0.0;

uniform float  EFX_VL_Light2HighlightScattering < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Edge Feathering"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Feathers the detected edge response into the light field.\n"
        "This changes the intensity ramp, not the depth-sampling\n"
        "radius."; > = 0.0;

uniform float  EFX_VL_Light2HighlightThickness < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Edge Band Thickness"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Dilates THIS light's edge band outward from the\n"
        "occluder's silhouette: a wider depth-edge cross is max'd\n"
        "into the base response, extending the band up to 3x while\n"
        "preserving the original narrow edge."; > = 0.0;

uniform float  EFX_VL_Light2HighlightOcclusion < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Edge Side Bias"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Selects the receiving side: 0 favors the far/background\n"
        "side, 0.5 keeps both sides, and 1 favors the near/occluder\n"
        "side."; > = 0.5;

uniform float  EFX_VL_Light2HighlightGloss < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Edge Concentration"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Concentrates the detected edge response. 0 broadens the\n"
        "response, 0.5 is linear, and 1 concentrates energy near\n"
        "the strongest detected depth edges."; > = 0.5;

uniform float  EFX_VL_Light2HighlightBloom < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Secondary Edge Glow"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Controls a separate, wide depth-edge glow around the main\n"
        "band. It can remain visible when Highlights is 0; this is\n"
        "not a screen-wide optical bloom pass."; > = 0.0;

uniform float  EFX_VL_Light2HighlightBlur < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Edge Softening"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Softens the base depth-edge response with diagonal samples.\n"
        "The separate Thickness contribution is retained while the\n"
        "base edge is softened."; > = 0.0;

uniform float  EFX_VL_Light2HighlightDepthBias < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Highlight Depth Bias"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "The depth where THIS light's highlight suppression begins\n"
        "(normalized linearized depth): highlights ride at full\n"
        "strength up to this depth and fade beyond it. 0.0 (the\n"
        "default) starts the fade from the camera plane; higher\n"
        "values extend the full-strength highlight band deeper into\n"
        "the scene before the fade begins."; > = 0.0;

uniform float  EFX_VL_Light2HighlightFalloff < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Highlight Depth Falloff"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip =
        "The span of THIS light's highlight fade, measured from the\n"
        "Highlight Depth Bias above: the suppression is a\n"
        "smoothstep from (bias) to (bias + falloff), so the\n"
        "highlights fade to zero over exactly this depth span."; > = 1.0;

uniform float EFX_VL_Light2HighlightDepthSensitivity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Edge Depth Noise Rejection"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Rejects small depth-gradient changes relative to receiver\n"
        "depth. Higher values suppress quantization noise on flat\n"
        "surfaces; 0 preserves the full measured response."; > = 0.25;

uniform float EFX_VL_Light2HighlightSurfaceResponse < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Light-Facing Surface Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Weights edge highlights by the depth-reconstructed surface\n"
        "normal facing THIS light. 0 disables normal reconstruction;\n"
        "higher values favor surfaces facing the emitter."; > = 0.0;

uniform int EFX_VL_Light2ColorHeader < ui_type = "radio"; ui_category = "Virtual Light 2"; ui_label = " "; ui_text = "\nVirtual Light 2 : Color"; ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below configure color response."; > = 0;

uniform int EFX_VL_Light2ColorPreset < ui_category = "Virtual Light 2"; ui_label = "Color Preset"; ui_type = "combo"; ui_items = "Natural\0Chroma\0Chromaticity Luma\0Luminance Hue\0Source\0Custom\0"; ui_tooltip =
        "Natural, Chroma, Chromaticity Luma, Luminance Hue, Source,\n"
        "Custom. Natural is the default. The hybrid modes use this\n"
        "light's Color control as the palette anchor."; > = 0;

uniform float3 EFX_VL_Light2Color       < ui_category = "Virtual Light 2"; ui_label = "Color"; ui_type = "color"; ui_tooltip =
        "The light's emitted color tint, in linear RGB (0-1 per\n"
        "channel). Multiplied with the Intensity and the glow\n"
        "falloff to produce the final emitted color. Used when this\n"
        "light's Color Preset is Custom; the default matches this\n"
        "light's Natural preset, so Custom starts exactly where\n"
        "Natural is."; > = float3(0.6, 0.8, 1.0);

uniform float  EFX_VL_Light2ColorAdaptation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Color Adaptation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "THIS light's chroma adaptation: progressively couples the\n"
        "light's emission color toward the scene's dominant\n"
        "light-source chromaticity (the shared 8-tap\n"
        "luminance-weighted ring estimate, fetched once per pixel\n"
        "for all three lights), keeping the emission's own\n"
        "luminance - warm scene light warms the glow, cool light\n"
        "cools it."; > = 0.0;

uniform float  EFX_VL_Light2ColorScattering      < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Color Scattering"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "THIS light's luminance-driven scattering tint: drives\n"
        "the light's emitted field brightness with the local scene\n"
        "luminance while keeping its chroma offsets - bright scene\n"
        "sources genuinely tint this light's glow around them (the\n"
        "Volumetric Fog scattering law, routed through the shared\n"
        "ScatteringTint core)."; > = 0.0;

uniform float  EFX_VL_Light2AmbientColorResponse < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Ambient Color Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Blends THIS light's emitted field toward a bounded\n"
        "wide-radius ambient estimate of the environment (the\n"
        "shared AmbientColor core - a fixed-radius 9-tap\n"
        "pixel-isotropic ring around the pixel, fetched once per\n"
        "frame-pixel for all three lights): the light inherits the\n"
        "environment's chroma and illumination."; > = 0.0;

uniform float EFX_VL_Light2AtmosphericTint < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Atmospheric Tint"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "THIS light's aerial-perspective color drift: progressively\n"
        "shifts its emitted color toward the shared atmospheric\n"
        "palette with depth, without changing its luminance.\n"
        "Independent of Atmospheric Perspective, which shapes the\n"
        "light's scattering intensity. 0 (the default) keeps the\n"
        "emitted color unchanged."; > = 0.0;

uniform float  EFX_VL_Light2Saturation           < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Saturation"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip =
        "Chroma shaping of THIS light's emitted field: 1.0 (the\n"
        "default) is exactly neutral; below 1.0 the light\n"
        "desaturates toward its own luma (cinematic aerial\n"
        "perspective); above 1.0 the chroma is exaggerated for\n"
        "stylized atmospheres. Brightness stays constant (the luma\n"
        "pivot)."; > = 1.0;

uniform float  EFX_VL_Light2CAVisibility < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "CA Visibility"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "THIS light's additive chromatic-aberration enhancement,\n"
        "active while Override Chromatic Aberration is enabled (the\n"
        "same per-feature CA Visibility pattern as the Adaptive\n"
        "Lens Sprite / Anamorphic / Vignette sliders)."; > = 0.0;

uniform int EFX_VL_Light2AnimHeader < ui_type = "radio"; ui_category = "Virtual Light 2"; ui_label = " "; ui_text = "\nVirtual Light 2 : Animations"; ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below configure animation."; > = 0;

uniform int    EFX_VL_Light2AnimMode    < ui_category = "Virtual Light 2"; ui_label = "Animation"; ui_type = "combo"; ui_items = "Static\0Orbit\0Drift\0Pulse\0Drift + Turbulence\0Drift + Gusts\0Drift + Turbulence + Gusts\0"; ui_tooltip =
        "Sets a light's movement mode: Static, Orbit, Drift, Pulse,\n"
        "or a combined Drift mode with turbulence and gusts."; > = 0;

uniform float  EFX_VL_Light2AnimSpeed   < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Anim Speed"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip =
        "The animation speed multiplier for the selected movement\n"
        "mode (and the shared turbulence/gust envelopes)."; > = 0.3;

uniform float  EFX_VL_Light2AnimStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Motion Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Scales the amplitude of the selected movement mode (the\n"
        "orbit radius, the drift reach, the turbulence displacement\n"
        "and the Pulse intensity modulation alike - the pulse\n"
        "envelope rides this strength). 1.0 (the default) keeps the\n"
        "calibrated amplitudes; 0 collapses the movement AND the\n"
        "pulse to a static, constant-intensity anchor."; > = 1.0;

uniform float EFX_VL_Light2Turbulence <
    __UNIFORM_SLIDER_FLOAT1
    ui_category = "Virtual Light 2";
    ui_label = "Turbulence";
    ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_tooltip =
        "THIS light's turbulence envelope (the Volumetric Dust\n"
        "motion model): a value-noise flow field displaces the\n"
        "animated light path, so the movement reads as organic air\n"
        "response instead of a pure Lissajous curve. Consumed by\n"
        "this light's Drift + Turbulence and Drift + Turbulence +\n"
        "Gusts animation modes; scaled by its Motion Strength.";
> = 0.35;

uniform float EFX_VL_Light2Gusts <
    __UNIFORM_SLIDER_FLOAT1
    ui_category = "Virtual Light 2";
    ui_label = "Gusts";
    ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_tooltip =
        "THIS light's gust envelope (the Volumetric Dust motion\n"
        "model): periodic wind surges lift the light's intensity\n"
        "and push its drift direction in believable pulses.\n"
        "Consumed by this light's Drift + Gusts and Drift +\n"
        "Turbulence + Gusts animation modes; scaled by its Motion\n"
        "Strength.";
> = 0.3;

// Shared lighting controls use the same order as Volumetric Fog and Dust.

// Per-light geometry, direct intensity, glow and depth-response extensions.

// Shared color-atmosphere controls use the same order as Volumetric Fog and Dust.

// Per-light optical and chromatic-aberration extensions.

// Per-light additive CA Visibility: it enhances the base fringe only
// where this light contributes and is fully bypassed at zero.

// Unique per-light shaft highlights: kept after all shared spatial,
// lighting, color-atmosphere and animation controls. Highlights defaults to zero.

// ===========================================================================
// 4. Virtual Light 3 (one parent group per light: the enable toggle
//    first, then the Positioning / Lighting / Color / Animation radio header
//    sections inside the group)
// ===========================================================================

uniform bool  EFX_VL_Light3Enable       < ui_category = "Virtual Light 3"; ui_label = "Enable Virtual Light 3"; ui_tooltip =
        "Toggle the third virtual light source on or off. When off,\n"
        "the light's positioning, animation, illumination and\n"
        "occlusion march are all bypassed for this slot (no shader\n"
        "cost beyond the enable check), and its motion-anchor\n"
        "accumulator snaps to zero.";  ui_category_closed = 1;> = false;

uniform int EFX_VL_Light3PositioningHeader <
    ui_type = "radio"; ui_category = "Virtual Light 3"; ui_label = " "; ui_text = "\nVirtual Light 3 : Positioning";
    ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below configure positioning.";
> = 0;

uniform int   EFX_VL_Light3Space        < ui_category = "Virtual Light 3"; ui_label = "Positioning Space"; ui_type = "combo"; ui_items = "View Space (Camera-Relative)\0Motion-Weighted (Flow-Compensated)\0Screen Space (Display-Fixed)\0Receiver-Tangent (Depth + Normal)\0"; ui_tooltip =
        "View Space uses depth-proportional coordinates and cursor\n"
        "parallax. Motion-Weighted adds trusted Framework flow;\n"
        "Screen Space keeps a display-fixed base with 2D movement.\n"
        "Receiver-Tangent adds cursor parallax from a local normal\n"
        "reconstructed from ReShade depth; view-space stays dominant.\n"
        "This is not a world-space camera transform."; > = 0;

uniform float3 EFX_VL_Light3Position    < __UNIFORM_SLIDER_FLOAT3 ui_category = "Virtual Light 3"; ui_label = "Position"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Sets a light's X/Y position and normalized depth. The\n"
        "coordinate meaning depends on Positioning Space; animation\n"
        "offsets this base position. Depth values below 0.01 clamp\n"
        "to 0.01 (the nearest placement)."; > = float3(0.4, -0.3, 0.4);

uniform float EFX_VL_Light3Scale        < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Scale"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "Global spatial multiplier on the light's footprint: scales\n"
        "the Light Size core radius, the Bloom halo radius and the\n"
        "falloff reach together. 1.0 (the default) keeps the\n"
        "calibrated sizes; 0.25 = quarter-size footprint; 4 =\n"
        "quadruple."; > = 1.0;

uniform float EFX_VL_Light3CameraResponse < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Camera Movement Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Controls cursor/flow movement and depth-aware multi-baseline\n"
        "normal refinement for this light as one response. View uses\n"
        "cursor-plane parallax; Motion-Weighted uses confidence/speed-\n"
        "weighted flow; Screen Space shifts the display anchor; Receiver-\n"
        "Tangent combines flow with a local depth-derived surface normal.\n"
        "0 bypasses movement, refinement and mouse/motion sampling.\n"
        ""; > = 1.0;

uniform int EFX_VL_Light3LightHeader < ui_type = "radio"; ui_category = "Virtual Light 3"; ui_label = " "; ui_text = "\nVirtual Light 3 : Lighting"; ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below configure light response."; > = 0;

uniform float  EFX_VL_Light3Intensity   < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Intensity"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.01; ui_tooltip =
        "Controls the main core and local halo emission. 0 bypasses\n"
        "that contribution; Light Shafts and Highlights remain\n"
        "independently controlled by their own intensity settings."; > = 0.0;

uniform float  EFX_VL_Light3Size        < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Light Size"; ui_min = 0.0; ui_max = 0.5; ui_step = 0.01; ui_tooltip =
        "The light's core radius (the tight disc around the source\n"
        "point), in fractions of the screen's larger dimension and\n"
        "scaled by the Positioning Scale. 0 (the default) adds no\n"
        "hard core, so the light is the Bloom halo alone (raise\n"
        "Scattering Intensity above 0 for that halo to emit); 0.05\n"
        "= a small sun-like disc; 0.5 = a huge core."; > = 0.0;

uniform float  EFX_VL_Light3Softness    < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Softness"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "The light's edge softness (penumbra). 0 = hard edge; 1.0 =\n"
        "fully soft gradient. Controls the smoothstep transition at\n"
        "the glow's boundary (both the core disc and the bloom\n"
        "falloff)."; > = 0.5;

uniform float  EFX_VL_Light3Bloom       < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Bloom Radius"; ui_min = 0.0; ui_max = 0.5; ui_step = 0.01; ui_tooltip =
        "The light's bloom halo radius (the spatial extent of the\n"
        "wide scattered glow), in fractions of the screen's larger\n"
        "dimension and scaled by the Positioning Scale. The halo's\n"
        "ENERGY is the product of Scattering Intensity and Glow\n"
        "Intensity (its spatial extent is this radius alone)."; > = 0.15;
uniform float  EFX_VL_Light3Glow < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Glow Intensity"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip =
        "THIS light's independent GLOW control: the energy\n"
        "multiplier on the bloom halo (the direct bloom read around\n"
        "the source), decoupled from the volumetric in-scatter that\n"
        "Scattering Intensity also drives."; > = 1.0;
uniform float  EFX_VL_Light3Scattering          < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Scattering Intensity"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.01; ui_tooltip =
        "Strength of this light's scattered halo and volumetric\n"
        "in-scattering. 0 disables scattered radiance; higher\n"
        "values increase the glow. The source core is unaffected."; > = 0.0;

uniform float  EFX_VL_Light3Attenuation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Distance Attenuation"; ui_min = 0.0; ui_max = 8.0; ui_step = 0.05; ui_tooltip =
        "The inverse falloff of the light over its view-space\n"
        "distance to the shading pixel: the contribution divides by\n"
        "(1 + distance x Attenuation). 0 (the default) disables the\n"
        "falloff entirely (uniform glow); higher values make the\n"
        "light fall off realistically with scene distance, so\n"
        "nearby geometry receives most of the illumination."; > = 0.0;

uniform float  EFX_VL_Light3DepthPerception     < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Depth Perception"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "THIS light's depth-band attenuation (the Volumetric\n"
        "depth-perception principle): the light's contribution\n"
        "fades across pixels whose depth leaves the light's own Z\n"
        "plane, so a light resting on a background wall does not\n"
        "glow over foreground objects crossing it."; > = 0.0;
uniform float  EFX_VL_Light3Luminescence< __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Luminescence"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "How much the light responds to scene brightness (the\n"
        "scene-brightness reactivity). At 0 the light is\n"
        "independent of scene brightness; at 1.0 the light's\n"
        "contribution is boosted where the scene is bright (the\n"
        "light glows brighter against illuminated scene areas)."; > = 0.0;

uniform float  EFX_VL_Light3BrightnessThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Brightness Threshold"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip =
        "THIS light's scene luminance threshold above which its\n"
        "luminescence response activates. Scene pixels brighter\n"
        "than this threshold drive this light's Luminescence\n"
        "response (its contribution is boosted where the scene is\n"
        "bright, creating the reactive glow). Each light resolves\n"
        "its own gate through the shared BrightnessGate core. 0.65\n"
        "is the balanced default. The gate feeds the Luminescence\n"
        "and Ambient Response channels; it has no effect while\n"
        "both are 0."; > = 0.65;

uniform float  EFX_VL_Light3LuminanceResponse   < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Luminance Response"; ui_min = 0.0; ui_max = 3.0; ui_step = 0.01; ui_tooltip =
        "Multiplier on this light's scene-brightness-driven\n"
        "illumination boost (the Ambient Response channel). 0\n"
        "removes the boost; 1.0 is unit response; 1.2 is the shared\n"
        "default. It has no effect while Ambient Response is 0\n"
        "(Luminescence has its own response scale)."; > = 1.2;
uniform float  EFX_VL_Light3AmbientResponse     < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Ambient Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "How much the scene's overall ambient brightness lifts THIS\n"
        "light's baseline intensity. At 0 the light is at its raw\n"
        "intensity; at 1.0 the light receives up to double\n"
        "intensity in the brightest scene regions (the scene's\n"
        "ambient brightness amplifies the glow). This light's\n"
        "brightness reactivity, distinct from its Luminescence\n"
        "slider."; > = 0.0;

uniform float  EFX_VL_Light3LightingContrast < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Lighting Contrast"; ui_min = 0.25; ui_max = 2.0; ui_step = 0.05; ui_tooltip =
        "Shapes THIS light's scene-driven response after its\n"
        "Brightness Threshold gate. Below 1 flattens the response;\n"
        "above 1 makes bright regions contribute more strongly and\n"
        "dim regions less. The light's base emission and spatial\n"
        "falloff are unaffected. 1.0 preserves the current lighting\n"
        "response."; > = 1.0;

uniform int EFX_VL_Light3LightingCurve < ui_category = "Virtual Light 3"; ui_label = "Lighting Response Curve"; ui_type = "combo"; ui_items = "Direct Contrast\0Smooth S-Curve\0Rational S-Curve\0"; ui_tooltip =
        "Direct Contrast keeps the linear transfer. Smooth S-Curve\n"
        "uses a cubic transition; Rational S-Curve provides stronger\n"
        "midtone separation. Curve choice 0 keeps the direct transfer.\n"
        ""; > = 0;
uniform float EFX_VL_Light3ContrastPivotOffset < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Contrast Pivot Offset"; ui_min = -0.25; ui_max = 0.25; ui_step = 0.01; ui_tooltip =
        "Moves the existing 0.5 contrast pivot within a bounded range.\n"
        "Negative values move it toward shadows; positive values move\n"
        "it toward highlights. 0 preserves the original pivot.\n"
        ""; > = 0.0;

uniform float  EFX_VL_Light3Anisotropy          < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Anisotropy"; ui_min = -0.85; ui_max = 0.85; ui_step = 0.01; ui_tooltip =
        "THIS light's Henyey-Greenstein phase function asymmetry,\n"
        "routed through the shared phase-response core (the same\n"
        "law the Volumetric Fog and Dust consumers use). Positive\n"
        "values produce forward-scattering (the glow concentrates\n"
        "in the direction of bright scene content); negative values\n"
        "back-scatter; 0 (the default) is isotropic and costs\n"
        "nothing."; > = 0.0;
uniform float  EFX_VL_Light3SurfaceResponse < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Surface Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Controls how light color interacts with the receiving\n"
        "surface. Higher values tint the light toward the surface\n"
        "color while keeping its energy bounded."; > = 0.0;

// --- Virtual Light 3: Light Shafts ----------------------------
uniform int EFX_VL_Light3ShaftsHeader < ui_type = "radio"; ui_category = "Virtual Light 3"; ui_label = " "; ui_text = "\nVirtual Light 3 : Light Shafts"; ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below configure this light's radial shafts."; > = 0;

uniform float EFX_VL_Light3ShaftsIntensity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Shaft Intensity"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip =
        "Scales shaft radiance independently of this light's core\n"
        "and bloom. 0 disables shaft sampling."; > = 0.0;
uniform int EFX_VL_Light3ShaftsSourceMode < ui_category = "Virtual Light 3"; ui_label = "Shaft Source Mode"; ui_type = "combo"; ui_items = "Light Position\0Manual Screen Position\0"; ui_tooltip =
        "Use this light's animated anchor or a manual screen\n"
        "coordinate as the shaft source. The light core is unchanged."; > = 0;
uniform float EFX_VL_Light3ShaftsManualX < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Manual Shaft Source X"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.001; ui_tooltip =
        "Horizontal normalized coordinate for Manual Screen\n"
        "Position. 0 is left; 1 is right."; > = 0.5;
uniform float EFX_VL_Light3ShaftsManualY < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Manual Shaft Source Y"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.001; ui_tooltip =
        "Vertical normalized coordinate for Manual Screen\n"
        "Position. 0 is top; 1 is bottom."; > = 0.5;
uniform float EFX_VL_Light3ShaftsTrackingStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Shaft Tracking Strength"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip =
        "Scales this light's shaft rays independently of Shaft\n"
        "Intensity. 0 skips shaft source and ray sampling."; > = 1.0;
uniform float EFX_VL_Light3ShaftsTrackingStability < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Shaft Tracking Stability"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Biases the source gather toward the selected light anchor.\n"
        "0 disables the stability prior; it also needs Shaft\n"
        "Tracking Radius above 0 to engage."; > = 0.0;
uniform float EFX_VL_Light3ShaftsTrackingRadius < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Shaft Tracking Radius"; ui_min = 0.0; ui_max = 160.0; ui_step = 1.0; ui_tooltip =
        "Pixel radius of the source-tracking prior. 0 disables\n"
        "the radius weighting; it also needs Shaft Tracking\n"
        "Stability above 0 to engage."; > = 0.0;
uniform float EFX_VL_Light3ShaftsTrackingSmoothing < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Shaft Tracking Smoothing"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Softens the spatial tracking falloff around the source.\n"
        "0 uses the unsmoothed prior; no temporal history is used."; > = 0.0;
uniform float EFX_VL_Light3ShaftsReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Shaft Reach"; ui_min = 0.1; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Fraction of the screen-space path integrated from source\n"
        "toward the receiver. Higher values extend beams farther."; > = 0.65;
uniform float EFX_VL_Light3ShaftsCurve < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Shaft Curve"; ui_min = -4.0; ui_max = 4.0; ui_step = 0.1; ui_tooltip =
        "Shapes shaft contrast in stops. 0 is linear; positive\n"
        "values sharpen beams and negative values soften them."; > = 1.0;
uniform float EFX_VL_Light3ShaftsAnisotropy < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Shaft Anisotropy"; ui_min = -0.8; ui_max = 0.8; ui_step = 0.01; ui_tooltip =
        "Henyey-Greenstein phase bias for this light's shafts.\n"
        "Positive values favour forward scattering; negative\n"
        "values favour back-scattering; 0 is isotropic."; > = 0.0;
uniform bool EFX_VL_Light3ShaftsBrightPass < ui_category = "Virtual Light 3"; ui_label = "Bright-Source Extraction"; ui_tooltip =
        "Extracts bright radiance before integration. Disable to\n"
        "smear broader scene content toward the light."; > = true;
uniform float EFX_VL_Light3ShaftsThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Source Threshold"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.01; ui_tooltip =
        "Minimum scene luminance retained by the bright pass.\n"
        "Higher values isolate intense emitters."; > = 0.75;
uniform float EFX_VL_Light3ShaftsSoftKnee < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Source Soft Knee"; ui_min = 0.001; ui_max = 2.0; ui_step = 0.01; ui_tooltip =
        "Softens the bright-pass transition to reduce source\n"
        "popping as scene exposure changes."; > = 0.35;
uniform float EFX_VL_Light3ShaftsNearDepthFloor < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Shaft Near-Depth Floor"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Suppresses the complete radial shaft field on pixels nearer\n"
        "than this normalized linear-depth floor. 0 disables it."; > = 0.0;
uniform float EFX_VL_Light3ShaftsExtinction < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Shaft Extinction"; ui_min = 0.0; ui_max = 8.0; ui_step = 0.01; ui_tooltip =
        "Beer-Lambert attenuation along the reconstructed path.\n"
        "0 disables distance extinction."; > = 0.5;

uniform int EFX_VL_Light3HighlightsHeader < ui_type = "radio"; ui_category = "Virtual Light 3"; ui_label = " "; ui_text = "\nVirtual Light 3 : Highlights"; ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below configure highlights."; > = 0;

uniform float  EFX_VL_Light3Highlights      < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Highlights"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Creates HIGHLIGHTS on objects blocking THIS light's rays\n"
        "(the streaks that wrap around an occluder's silhouette).\n"
        "The light sits at its scene position; scene objects\n"
        "occlude it and its glow passes AROUND the occluder's\n"
        "silhouette as a halo."; > = 0.0;

uniform float  EFX_VL_Light3HighlightThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Highlight Threshold"; ui_min = 0.0; ui_max = 0.95; ui_step = 0.01; ui_tooltip =
        "Minimum brightness of THIS light's resolved field required\n"
        "for its occluder-edge highlight enhancement. Independent\n"
        "of Highlights (the boost intensity), the light's base\n"
        "Intensity and the scene Brightness Threshold (the separate\n"
        "luminescence gate). 0 disables threshold qualification and\n"
        "preserves the existing highlight result."; > = 0.0;

uniform float  EFX_VL_Light3HighlightSpread < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Edge Detection Radius"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Scales the depth-edge detection footprint from one to three\n"
        "full-resolution pixels. Larger values detect broader\n"
        "silhouettes; this is a screen-space radius."; > = 0.0;

uniform float  EFX_VL_Light3HighlightScattering < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Edge Feathering"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Feathers the detected edge response into the light field.\n"
        "This changes the intensity ramp, not the depth-sampling\n"
        "radius."; > = 0.0;

uniform float  EFX_VL_Light3HighlightThickness < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Edge Band Thickness"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Dilates THIS light's edge band outward from the\n"
        "occluder's silhouette: a wider depth-edge cross is max'd\n"
        "into the base response, extending the band up to 3x while\n"
        "preserving the original narrow edge."; > = 0.0;

uniform float  EFX_VL_Light3HighlightOcclusion < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Edge Side Bias"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Selects the receiving side: 0 favors the far/background\n"
        "side, 0.5 keeps both sides, and 1 favors the near/occluder\n"
        "side."; > = 0.5;

uniform float  EFX_VL_Light3HighlightGloss < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Edge Concentration"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Concentrates the detected edge response. 0 broadens the\n"
        "response, 0.5 is linear, and 1 concentrates energy near\n"
        "the strongest detected depth edges."; > = 0.5;

uniform float  EFX_VL_Light3HighlightBloom < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Secondary Edge Glow"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Controls a separate, wide depth-edge glow around the main\n"
        "band. It can remain visible when Highlights is 0; this is\n"
        "not a screen-wide optical bloom pass."; > = 0.0;

uniform float  EFX_VL_Light3HighlightBlur < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Edge Softening"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Softens the base depth-edge response with diagonal samples.\n"
        "The separate Thickness contribution is retained while the\n"
        "base edge is softened."; > = 0.0;

uniform float  EFX_VL_Light3HighlightDepthBias < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Highlight Depth Bias"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "The depth where THIS light's highlight suppression begins\n"
        "(normalized linearized depth): highlights ride at full\n"
        "strength up to this depth and fade beyond it. 0.0 (the\n"
        "default) starts the fade from the camera plane; higher\n"
        "values extend the full-strength highlight band deeper into\n"
        "the scene before the fade begins."; > = 0.0;

uniform float  EFX_VL_Light3HighlightFalloff < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Highlight Depth Falloff"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip =
        "The span of THIS light's highlight fade, measured from the\n"
        "Highlight Depth Bias above: the suppression is a\n"
        "smoothstep from (bias) to (bias + falloff), so the\n"
        "highlights fade to zero over exactly this depth span."; > = 1.0;

uniform float EFX_VL_Light3HighlightDepthSensitivity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Edge Depth Noise Rejection"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Rejects small depth-gradient changes relative to receiver\n"
        "depth. Higher values suppress quantization noise on flat\n"
        "surfaces; 0 preserves the full measured response."; > = 0.25;

uniform float EFX_VL_Light3HighlightSurfaceResponse < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Light-Facing Surface Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Weights edge highlights by the depth-reconstructed surface\n"
        "normal facing THIS light. 0 disables normal reconstruction;\n"
        "higher values favor surfaces facing the emitter."; > = 0.0;

uniform int EFX_VL_Light3ColorHeader < ui_type = "radio"; ui_category = "Virtual Light 3"; ui_label = " "; ui_text = "\nVirtual Light 3 : Color"; ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below configure color response."; > = 0;

uniform int EFX_VL_Light3ColorPreset < ui_category = "Virtual Light 3"; ui_label = "Color Preset"; ui_type = "combo"; ui_items = "Natural\0Chroma\0Chromaticity Luma\0Luminance Hue\0Source\0Custom\0"; ui_tooltip =
        "Natural, Chroma, Chromaticity Luma, Luminance Hue, Source,\n"
        "Custom. Natural is the default. The hybrid modes use this\n"
        "light's Color control as the palette anchor."; > = 0;

uniform float3 EFX_VL_Light3Color       < ui_category = "Virtual Light 3"; ui_label = "Color"; ui_type = "color"; ui_tooltip =
        "The light's emitted color tint, in linear RGB (0-1 per\n"
        "channel). Multiplied with the Intensity and the glow\n"
        "falloff to produce the final emitted color. Used when this\n"
        "light's Color Preset is Custom; the default matches this\n"
        "light's Natural preset, so Custom starts exactly where\n"
        "Natural is."; > = float3(1.0, 0.6, 0.8);

uniform float  EFX_VL_Light3ColorAdaptation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Color Adaptation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "THIS light's chroma adaptation: progressively couples the\n"
        "light's emission color toward the scene's dominant\n"
        "light-source chromaticity (the shared 8-tap\n"
        "luminance-weighted ring estimate, fetched once per pixel\n"
        "for all three lights), keeping the emission's own\n"
        "luminance - warm scene light warms the glow, cool light\n"
        "cools it."; > = 0.0;

uniform float  EFX_VL_Light3ColorScattering      < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Color Scattering"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "THIS light's luminance-driven scattering tint: drives\n"
        "the light's emitted field brightness with the local scene\n"
        "luminance while keeping its chroma offsets - bright scene\n"
        "sources genuinely tint this light's glow around them (the\n"
        "Volumetric Fog scattering law, routed through the shared\n"
        "ScatteringTint core)."; > = 0.0;

uniform float  EFX_VL_Light3AmbientColorResponse < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Ambient Color Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Blends THIS light's emitted field toward a bounded\n"
        "wide-radius ambient estimate of the environment (the\n"
        "shared AmbientColor core - a fixed-radius 9-tap\n"
        "pixel-isotropic ring around the pixel, fetched once per\n"
        "frame-pixel for all three lights): the light inherits the\n"
        "environment's chroma and illumination."; > = 0.0;

uniform float EFX_VL_Light3AtmosphericTint < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Atmospheric Tint"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "THIS light's aerial-perspective color drift: progressively\n"
        "shifts its emitted color toward the shared atmospheric\n"
        "palette with depth, without changing its luminance.\n"
        "Independent of Atmospheric Perspective, which shapes the\n"
        "light's scattering intensity. 0 (the default) keeps the\n"
        "emitted color unchanged."; > = 0.0;

uniform float  EFX_VL_Light3Saturation           < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Saturation"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip =
        "Chroma shaping of THIS light's emitted field: 1.0 (the\n"
        "default) is exactly neutral; below 1.0 the light\n"
        "desaturates toward its own luma (cinematic aerial\n"
        "perspective); above 1.0 the chroma is exaggerated for\n"
        "stylized atmospheres. Brightness stays constant (the luma\n"
        "pivot)."; > = 1.0;

uniform float  EFX_VL_Light3CAVisibility < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "CA Visibility"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "THIS light's additive chromatic-aberration enhancement,\n"
        "active while Override Chromatic Aberration is enabled (the\n"
        "same per-feature CA Visibility pattern as the Adaptive\n"
        "Lens Sprite / Anamorphic / Vignette sliders)."; > = 0.0;

uniform int EFX_VL_Light3AnimHeader < ui_type = "radio"; ui_category = "Virtual Light 3"; ui_label = " "; ui_text = "\nVirtual Light 3 : Animations"; ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below configure animation."; > = 0;

uniform int    EFX_VL_Light3AnimMode    < ui_category = "Virtual Light 3"; ui_label = "Animation"; ui_type = "combo"; ui_items = "Static\0Orbit\0Drift\0Pulse\0Drift + Turbulence\0Drift + Gusts\0Drift + Turbulence + Gusts\0"; ui_tooltip =
        "Sets a light's movement mode: Static, Orbit, Drift, Pulse,\n"
        "or a combined Drift mode with turbulence and gusts."; > = 0;

uniform float  EFX_VL_Light3AnimSpeed   < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Anim Speed"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip =
        "The animation speed multiplier for the selected movement\n"
        "mode (and the shared turbulence/gust envelopes)."; > = 0.3;

uniform float  EFX_VL_Light3AnimStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Motion Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Scales the amplitude of the selected movement mode (the\n"
        "orbit radius, the drift reach, the turbulence displacement\n"
        "and the Pulse intensity modulation alike - the pulse\n"
        "envelope rides this strength). 1.0 (the default) keeps the\n"
        "calibrated amplitudes; 0 collapses the movement AND the\n"
        "pulse to a static, constant-intensity anchor."; > = 1.0;

uniform float EFX_VL_Light3Turbulence <
    __UNIFORM_SLIDER_FLOAT1
    ui_category = "Virtual Light 3";
    ui_label = "Turbulence";
    ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_tooltip =
        "THIS light's turbulence envelope (the Volumetric Dust\n"
        "motion model): a value-noise flow field displaces the\n"
        "animated light path, so the movement reads as organic air\n"
        "response instead of a pure Lissajous curve. Consumed by\n"
        "this light's Drift + Turbulence and Drift + Turbulence +\n"
        "Gusts animation modes; scaled by its Motion Strength.";
> = 0.35;

uniform float EFX_VL_Light3Gusts <
    __UNIFORM_SLIDER_FLOAT1
    ui_category = "Virtual Light 3";
    ui_label = "Gusts";
    ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_tooltip =
        "THIS light's gust envelope (the Volumetric Dust motion\n"
        "model): periodic wind surges lift the light's intensity\n"
        "and push its drift direction in believable pulses.\n"
        "Consumed by this light's Drift + Gusts and Drift +\n"
        "Turbulence + Gusts animation modes; scaled by its Motion\n"
        "Strength.";
> = 0.3;

// Shared lighting controls use the same order as Volumetric Fog and Dust.

// Per-light geometry, direct intensity, glow and depth-response extensions.

// Shared color-atmosphere controls use the same order as Volumetric Fog and Dust.

// Per-light optical and chromatic-aberration extensions.

// Per-light additive CA Visibility: it enhances the base fringe only
// where this light contributes and is fully bypassed at zero.

// Unique per-light shaft highlights: kept after all shared spatial,
// lighting, color-atmosphere and animation controls. Highlights defaults to zero.

// ===========================================================================
// 5. Blending (centralized EchelonFX blending + standardized local override)
// ===========================================================================
uniform bool  EFX_VL_OverrideBlend < ui_category = "Blending"; ui_category_toggle = 1; ui_label = "Override Blending Mode"; ui_tooltip =
        "When enabled, this effect uses its local Blend Mode and\n"
        "Opacity. Otherwise, it follows the Framework blending\n"
        "settings.";  ui_category_closed = 1;> = false;
uniform int   EFX_VL_Blend         < ui_category = "Blending"; ui_label = "Blend Mode"; ui_type = "combo"; ui_items = "Normal\0Add\0Screen\0Multiply\0Overlay\0Soft Light\0Hard Light\0Difference\0Lighten\0Darken\0Color Dodge\0Color Burn\0Exclusion\0Hue\0Saturation\0Color\0Luminosity\0Linear Burn\0Linear Dodge\0Vivid Light\0Linear Light\0Pin Light\0Hard Mix\0"; ui_tooltip =
        "Selects how this effect is composited with the source\n"
        "image. Normal uses the standard effect composite; other\n"
        "modes apply the selected blend operation."; > = 0;
uniform float EFX_VL_Opacity       < __UNIFORM_SLIDER_FLOAT1 ui_category = "Blending"; ui_label = "Opacity"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Final mix between the game image and the composited\n"
        "virtual lights result."; > = 1.0;

// ===========================================================================
// 6. Film Grain (centralized EchelonFX grain + standardized local override)
// ===========================================================================
uniform bool EFX_VL_OverrideGrain <
    ui_category = "Film Grain";
    ui_category_toggle = 1;
    ui_label = "Override Film Grain";
    ui_tooltip =
        "Adds this effect's local Film Grain within its active\n"
        "region, after the Framework's full-screen grain pass.\n"
        "Disabled: no local grain is added.";
 ui_category_closed = 1;> = false;
uniform int EFX_VL_Grain <
    ui_category = "Film Grain";
    ui_label = "Implementation";
    ui_type = "combo";
    ui_items = "None\0Emulsion\0Energy Conservative\0Digital Sensor\0Gaussian Multiplicative\0Rotated Perlin\0Density Perlin\0Simplex Gradient\0Quantized Halide\0Correlated Grain\0";
    ui_tooltip =
        "Selects the shared grain family. The order groups emulsion,\n"
        "energy-conservative and sensor-domain noise, structured\n"
        "gradient fields, then quantized and correlated variants.\n"
        "These are distinct noise models, not a quality scale.";
> = 0;
uniform float EFX_VL_GrainAmount < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Amount"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the framework's Film Grain Amount - only\n"
        "active when Override Film Grain is enabled. Strength of\n"
        "the grain (0 bypasses before any noise evaluation)."; > = 0.0;
uniform float EFX_VL_GrainSize < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Size"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "LOCAL override of the framework's Film Grain Size - only\n"
        "active when Override Film Grain is enabled. Grain cell\n"
        "size in pixels."; > = 1.0;
uniform float EFX_VL_GrainAnchor < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Anchor"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the framework's Grain Anchor - only\n"
        "active when Override Film Grain is enabled. The luminance\n"
        "the grain response is centered on."; > = 0.18;
uniform float EFX_VL_GrainShadowReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Shadow Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the framework's Grain Shadow Reach -\n"
        "only active when Override Film Grain is enabled. How far\n"
        "below the anchor the grain response fades out."; > = 0.18;
uniform float EFX_VL_GrainHighlightReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Highlight Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the framework's Grain Highlight Reach -\n"
        "only active when Override Film Grain is enabled. How far\n"
        "above the anchor the grain response fades out."; > = 0.5;
uniform float EFX_VL_GrainDecorrelation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Color Decorrelation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "LOCAL override of the framework's Grain Color\n"
        "Decorrelation - only active when Override Film Grain is\n"
        "enabled. Mix between monochrome grain and independent\n"
        "per-channel dye-layer grain."; > = 0.0;

uniform float EFX_VL_GrainAnimationSpeed < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Film Grain"; ui_label = "Grain Animation Speed";
    ui_min = 0.0; ui_max = 4.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the Framework Grain Animation Speed.\n"
        "0 freezes the selected pattern; 1 is nominal; higher values\n"
        "accelerate its flicker or shimmer. Used only while Override\n"
        "Film Grain is enabled.";
> = 1.0;

// ===========================================================================
// 7. Depth Buffer (centralized EchelonFX depth system + local override)
// ===========================================================================
uniform bool  EFX_VL_OverrideDepth  < ui_category = "Depth Buffer"; ui_category_toggle = 1; ui_label = "Override Depth Buffer"; ui_tooltip =
        "When enabled, this effect uses its local Depth Range\n"
        "settings. Otherwise, it follows the Framework depth\n"
        "settings.";  ui_category_closed = 1;> = false;
uniform int   EFX_VL_DepthLayer     < ui_category = "Depth Buffer"; ui_label = "Depth Range"; ui_type = "combo"; ui_items = "Full Screen\0Foreground\0Midground\0Background\0Midground + Background\0Custom Range\0"; ui_tooltip =
        "Limits where the virtual lights render, in ReShade\n"
        "normalized linearized depth. Full Screen preserves\n"
        "full-frame behavior at zero extra gate cost; the named\n"
        "presets gate the lights to one depth band of the scene;\n"
        "Custom Range uses the two sliders below."; > = 0;
uniform float EFX_VL_DepthNear      < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Near Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip =
        "Near culling point for the Custom Range preset, in\n"
        "normalized linearized depth (0 = near plane). Ignored by\n"
        "the other presets."; > = 0.0;
uniform float EFX_VL_DepthFar       < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Far Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip =
        "Far culling point for the Custom Range preset, in\n"
        "normalized linearized depth (1 = far plane / sky). Ignored\n"
        "by the other presets."; > = 1.0;
uniform float EFX_VL_DepthCull      < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Culling Softness"; ui_min = 0.0; ui_max = 0.25; ui_step = 0.005; ui_tooltip =
        "Width of the smooth transition at both culling points. 0\n"
        "produces a hard step; larger values feather the near/far\n"
        "boundaries so the gate never shows as a visible edge."; > = 0.02;

// ===========================================================================
// 8. Ray Tracing (local override group: the occlusion implementations and
//    the shared ray/step contract)
// ===========================================================================
uniform bool EFX_VL_OverrideRT < ui_category = "Ray Tracing"; ui_category_toggle = 1; ui_label = "Override Ray Tracing"; ui_tooltip =
        "When enabled, this effect runs its own occlusion\n"
        "implementation (selected below) regardless of the global\n"
        "Enable Ray Tracing toggle in 'EchelonFX | Framework'. The\n"
        "override IS the enable - there is no separate local Enable\n"
        "Ray Tracing toggle.";  ui_category_closed = 1;> = false;
uniform int EFX_VL_RTImplementation < ui_category = "Ray Tracing"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "Binary Occlusion Rays\0Standard Ray Tracing (Light-Shaft Occlusion)\0Volumetric Raymarching\0"; ui_tooltip =
        "Selects each light's visibility estimator. Binary\n"
        "Occlusion Rays are the lowest-cost hard visibility path;\n"
        "Standard Ray Tracing adds partial attenuation for thin and\n"
        "shallow blockers; Volumetric Raymarching also gathers\n"
        "in-scattered scene light along the ray. The volumetric\n"
        "mode performs additional sampling (its gathered glow is\n"
        "scaled by the light's Scattering Intensity, so it needs\n"
        "that control above 0), and all ray/step budgets scale\n"
        "with Quality."; > = 0;
uniform float EFX_VL_RTRayLength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Ray Length"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "The occlusion march reach toward each light, as a\n"
        "multiplier of the pixel-to-light distance: 1.0 (the\n"
        "default) marches the full path to the light; 0.25 marches\n"
        "a quarter of the way (only the closest blockers register);\n"
        "above 1.0 the probes extend past the light so occluders\n"
        "farther along the view ray are detected while each probe\n"
        "step becomes coarser."; > = 1.0;
uniform int EFX_VL_RTJitterPattern < ui_category = "Ray Tracing"; ui_label = "Jitter Pattern"; ui_type = "combo"; ui_items = "Off\0Interleaved Gradient\0Blue Noise\0"; ui_tooltip =
        "Off disables jitter and keeps the light occlusion probes\n"
        "at their unoffset deterministic positions. Interleaved\n"
        "Gradient selects the procedural IGN phase and enables\n"
        "frame-to-frame golden-ratio rotation. Blue Noise selects\n"
        "the shared blue-noise phase and enables the same rotation."; > = 0;
uniform int EFX_VL_RTAdvancedHeader < ui_type = "radio"; ui_category = "Ray Tracing"; ui_label = " "; ui_text = "\nRay Tracing : Advanced"; ui_tooltip =
        "Section label, not a functional control. The controls\n"
        "below are implementation-specific ray-tracing parameters\n"
        "for the selected effect path. Unused controls are ignored.\n"
        "This header is inert and has no effect on the image.\n"
        ""; > = 0;
uniform float EFX_VL_RTStepLength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "March Step Length"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "Scales how the march distributes its probes over the ray\n"
        "length: 1.0 (the default) spreads the quality-scaled step\n"
        "count evenly across the reach; values below 1.0\n"
        "concentrate the probes near the receiver (coarse far\n"
        "field); values above 1.0 stretch the probes toward the\n"
        "light (fine far field) - the same coverage law the shared\n"
        "march taxonomy exposes."; > = 1.0;
uniform float EFX_VL_RTOcclusionBias < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Occlusion Shell Thickness"; ui_min = 0.0; ui_max = 0.1; ui_step = 0.002; ui_tooltip =
        "Sets the depth thickness used to attenuate light behind\n"
        "blockers. Higher values soften visibility across thin or\n"
        "shallow occluders; 0 uses a hard test."; > = 0.02;
uniform float EFX_VL_RTOcclusionDensity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Occlusion Density"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip =
        "The Beer-Lambert optical depth of the Volumetric\n"
        "Raymarching implementation's glow absorption: the\n"
        "collected in-scatter is extinguished through this density\n"
        "along the marched path (higher values concentrate the glow\n"
        "near the light, lower values let the collected scene light\n"
        "travel farther)."; > = 1.0;

// ===========================================================================
// 9. Adaptive Sampling (local override group: the shared budget policy)
// ===========================================================================
uniform bool EFX_VL_OverrideAS < ui_category = "Adaptive Sampling"; ui_category_toggle = 1; ui_label = "Override Adaptive Sampling"; ui_tooltip =
        "When enabled, this effect uses its own Sampling Policy\n"
        "selection below instead of the global setting published by\n"
        "the 'EchelonFX | Framework' effect's Adaptive Sampling\n"
        "group. Disabled by default: the effect follows the\n"
        "framework's global Enable Adaptive Sampling master switch\n"
        "(Fixed Quality while that switch is off).";  ui_category_closed = 1;> = false;
uniform int EFX_VL_SamplingPolicy < ui_category = "Adaptive Sampling"; ui_label = "Sampling Policy"; ui_type = "combo"; ui_items = "Fixed Quality\0Depth/Edge Adaptive\0Frame-Time Guard\0Hybrid Adaptive\0"; ui_tooltip =
        "The local default sampling policy for the occlusion\n"
        "marches. Fixed Quality keeps the quality ladder's budget;\n"
        "Depth/Edge Adaptive weights it by the local depth-edge\n"
        "complexity from the shared depth-gradient edge detector;\n"
        "Frame-Time Guard scales down the march budget when\n"
        "measured frame time exceeds the target; Hybrid combines\n"
        "both signals."; > = 0;
uniform float EFX_VL_TargetFrameTimeMs < __UNIFORM_SLIDER_FLOAT1 ui_category = "Adaptive Sampling"; ui_label = "Target Frame Time (Ms)"; ui_min = 8.0; ui_max = 50.0; ui_step = 0.5; ui_tooltip =
        "The frame-time target of the Frame-Time Guard policy: when\n"
        "the measured frame time exceeds this target the march\n"
        "budgets scale down toward the minimum budget ratio."; > = 16.7;
uniform float EFX_VL_MinimumBudgetRatio < __UNIFORM_SLIDER_FLOAT1 ui_category = "Adaptive Sampling"; ui_label = "Minimum Sample Budget Ratio"; ui_min = 0.25; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "The floor of the frame-time-scaled budgets, as a ratio of\n"
        "the requested count (the same shared floor the other\n"
        "adaptive-sampling consumers apply). This effect's LOCAL\n"
        "floor applies while Override Adaptive Sampling is enabled;\n"
        "with the override off the framework's own global floor\n"
        "(its Adaptive Sampling group) is consumed instead, and\n"
        "this slider is inert."; > = 0.5;

// ===========================================================================
// 10. Motion Vectors (consumer-side acceptance for motion-anchor offset updates)
// ===========================================================================
uniform bool EFX_VL_OverrideMotion < ui_category = "Motion Vectors"; ui_category_toggle = 1; ui_label = "Override Motion Vectors"; ui_tooltip =
        "When enabled, this effect applies its local confidence\n"
        "threshold to the published motion vectors used by tracked\n"
        "light anchors. Otherwise, anchors inherit the\n"
        "Framework provider's valid/current-frame publication gate."; ui_category_closed = 1;> = false;
uniform float EFX_VL_MotionConfidence < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "Confidence Threshold"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Consumer-side acceptance threshold on the published\n"
        "vectors' confidence, applied while 'Override Motion\n"
        "Vectors' is enabled. Higher values reject uncertain\n"
        "motion-anchor updates more strongly, reducing accumulated\n"
        "drift at the cost of fewer motion-assisted updates."; > = 0.5;

// ===========================================================================
// 11. Chromatic Aberration (the CA framework integration)
// ===========================================================================
uniform bool  EFX_VL_OverrideCA     < ui_category = "Chromatic Aberration"; ui_category_toggle = 1; ui_label = "Override Chromatic Aberration"; ui_tooltip =
        "Adds local chromatic aberration within this effect's\n"
        "active region, after the Framework's full-screen CA pass.\n"
        "Disabled: no local CA is added.";  ui_category_closed = 1;> = false;
uniform int   EFX_VL_CA             < ui_category = "Chromatic Aberration"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "None\0RGB Shift\0Radial Zoom\0Spectral Dispersion\0Spectral Fringe\0Lens Profile\0"; ui_tooltip =
        "Selects the chromatic-aberration style for this effect.\n"
        "The order progresses from channel offsets and radial\n"
        "scaling to spectral dispersion and fringe reconstruction,\n"
        "with the lens-profile model as the most advanced option."; > = 0;
uniform float EFX_VL_CAStrength     < __UNIFORM_SLIDER_FLOAT1 ui_category = "Chromatic Aberration"; ui_label = "CA Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Displacement magnitude of the selected\n"
        "chromatic-aberration style. 0 disables the fringing\n"
        "entirely."; > = 0.1;
uniform float EFX_VL_CASpread       < __UNIFORM_SLIDER_FLOAT1 ui_category = "Chromatic Aberration"; ui_label = "CA Spread"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip =
        "Local override for the framework's CA Spread (the spatial\n"
        "spread of the chromatic-aberration fringe). 1.0 (the\n"
        "default) keeps each style's calibrated displacement;\n"
        "higher values widen the fringe area; lower values tighten\n"
        "it. Applies only while 'Override Chromatic Aberration' is\n"
        "enabled; with the override off the Framework's full-screen\n"
        "chromatic aberration covers the frame and no local fringe is\n"
        "added."; > = 1.0;

// ===========================================================================
// 12. Debanding & Dithering (centralized EchelonFX DD + local override)
// ===========================================================================
uniform bool  EFX_VL_OverrideDD        < ui_category = "Debanding & Dithering"; ui_category_toggle = 1; ui_label = "Override Debanding & Dithering"; ui_tooltip =
        "Adds local debanding and dithering within this effect's\n"
        "active region, after the Framework's full-screen pass.\n"
        "Disabled: no local DD is applied.";  ui_category_closed = 1;> = false;
uniform int   EFX_VL_DebandMode        < ui_category = "Debanding & Dithering"; ui_label = "Debanding System"; ui_type = "combo"; ui_items = "Off\0Standard\0Advanced\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Debanding\n"
        "system' selector, applied to this effect's composite\n"
        "output only while 'Override Debanding & Dithering' is\n"
        "enabled. Virtual lights gradients are banding-prone, so\n"
        "the shared system applies here like on every integrating\n"
        "effect."; > = 0;
uniform float EFX_VL_DebandStrength    < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Debanding Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Per-effect counterpart of the framework's 'Debanding\n"
        "strength' slider. Applies only while 'Override Debanding &\n"
        "Dithering' is enabled."; > = 0.75;
uniform float EFX_VL_DebandThreshold   < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Banding Detection Threshold"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "Per-effect counterpart of the framework's 'Banding\n"
        "detection threshold' slider, in LSB units of the resolved\n"
        "output bit depth. Applies only while 'Override Debanding &\n"
        "Dithering' is enabled."; > = 1.0;
uniform int   EFX_VL_DebandSampling    < ui_category = "Debanding & Dithering"; ui_label = "Sampling Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Sampling\n"
        "quality' selector for the debanding neighborhood. Global\n"
        "follows the shared quality level of the 'EchelonFX |\n"
        "Framework' effect. Applies only while 'Override Debanding\n"
        "& Dithering' is enabled."; > = 4;
uniform int   EFX_VL_DitherMode        < ui_category = "Debanding & Dithering"; ui_label = "Dithering System"; ui_type = "combo"; ui_items = "Off\0Ordered\0Blue Noise\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Dithering\n"
        "system' selector, applied after debanding right before the\n"
        "quantizing output write. Applies only while 'Override\n"
        "Debanding & Dithering' is enabled."; > = 0;
uniform float EFX_VL_DitherStrength    < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Dithering Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Per-effect counterpart of the framework's 'Dithering\n"
        "strength' slider: 1.0 is the classic full-scale dither\n"
        "(+/- 0.5 LSB of the resolved output bit depth). Applies\n"
        "only while 'Override Debanding & Dithering' is enabled."; > = 1.0;
uniform int   EFX_VL_OutputBitDepth   < ui_category = "Debanding & Dithering"; ui_label = "Output Bit Depth"; ui_type = "combo"; ui_items = "Auto\06-bit\08-bit\010-bit\016-bit\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Output bit\n"
        "depth' selector: Auto resolves through ReShade's runtime\n"
        "macros. Applies only while 'Override Debanding &\n"
        "Dithering' is enabled."; > = 0;

// ===========================================================================
// 13. Debug (centralized EchelonFX debug routing)
// ===========================================================================
uniform int EFX_VL_Debug <
    ui_category = "Debug";
    ui_label = "Debug View";
    ui_type = "combo";
    ui_items = "Normal\0Split Screen A/B\0Raw Effect\0Absolute Difference\0Signed Contribution\0Depth Buffer\0Light Field\0CA Fringe\0Brightness Gate\0Occlusion\0Banding Detection\0Debanding Contribution\0Dithering Signal\0";
    ui_tooltip =
        "Diagnostic views; 0-5 follow the shared EchelonFX debug\n"
        "contract (Normal, Split Screen A/B against the\n"
        "framework-captured pristine frame, Raw Effect, Absolute\n"
        "Difference, Signed Contribution and the Depth Buffer layer\n"
        "view). 6-9 show the Light Field, CA Fringe, Brightness Gate\n"
        "and Occlusion; 10-12 preview the Debanding & Dithering\n"
        "systems.";
 ui_category_closed = 1;> = 0;

// Hidden source uniforms are declared by each effect; ReShade does not merge
// declarations between effects. The depth-availability source is retained for
// the Framework-off fallback. With Framework active, depth validity comes from
// the shared control texture.
// ===========================================================================
uniform float EFX_VL_Timer < source = "timer"; hidden = true; >;
uniform bool  EFX_VL_DepthAvailable < source = "bufready_depth"; hidden = true; >;
uniform float EFX_VL_FrameTime < source = "frametime"; hidden = true; >;

// ===========================================================================
// Helper: animated light position + intensity (the shared animation taxonomy)
// ===========================================================================
void EFX_VL_AnimateLight(
    int animMode, float animSpeed, float animStrength,
    float3 basePosition, float baseIntensity,
    float timeSeconds, float turbulence, float gusts, float seed,
    out float3 outPosition, out float outIntensity)
{
    outPosition = basePosition;
    outIntensity = baseIntensity;
    [branch] if (animMode == 0 || animSpeed <= 0.0)
        return;
    const float amp = saturate(animStrength);
    const float t = timeSeconds * animSpeed;
    bool driftMode = (animMode == 2 || animMode == 4 || animMode == 5 || animMode == 6);
    [branch] if (animMode == 1) // Orbit
    {
        // Orbit the light around its OWN base position (the documented
        // behavior): a circular sweep of radius 0.25 x Motion Strength in
        // normalized screen space, so each light circles its own anchor.
        const float angle = t * 3.14159 * 0.4;
        const float orbitRadius = 0.25 * amp;
        outPosition.x = basePosition.x + cos(angle) * orbitRadius;
        outPosition.y = basePosition.y + sin(angle) * orbitRadius;
    }
    [branch] if (driftMode) // Drift (also the base of the combination modes)
    {
        const float2 drift = float2(sin(t * 0.7) * 0.3, cos(t * 0.5) * 0.3) * amp;
        outPosition.xy += drift;
    }
    [branch] if (animMode == 4 || animMode == 6) // Turbulence layer
    {
        // The shared value-noise flow displacement (the Volumetric Dust
        // turbulence taxonomy): two octaves of the suite's value-noise core
        // displace the path organically. The seed keeps the three lights'
        // flow fields decorrelated.
        const float n1 = EFX_VCore_ValueNoise3(float3(basePosition.xy * 3.0 + seed, t * 0.35));
        const float n2 = EFX_VCore_ValueNoise3(float3(basePosition.xy * 6.0 + seed * 1.7, t * 0.7 + 11.3));
        const float2 turb = (float2(n1, n2) - 0.5) * 0.25 * saturate(turbulence) * amp;
        outPosition.xy += turb;
    }
    [branch] if (animMode == 5 || animMode == 6) // Gust layer
    {
        // The shared gust envelope (the Volumetric Dust gust taxonomy): a
        // periodic surge lifts the intensity and pushes the drift direction.
        const float gustEnv = 0.5 + 0.5 * sin(t * 0.9 + seed * 6.2831);
        const float surge = saturate(gustEnv * gustEnv * gustEnv) * saturate(gusts) * amp;
        outIntensity = baseIntensity * (1.0 + surge * 0.6);
        outPosition.xy += float2(sin(t * 0.7), cos(t * 0.5)) * surge * 0.15;
    }
    [branch] if (animMode == 3) // Pulse (intensity only, no position change)
    {
        const float pulse = 0.5 + 0.5 * sin(t * 3.14159 * 0.8);
        outIntensity = baseIntensity * lerp(1.0, lerp(0.4, 1.3, pulse), amp);
    }
}

// ===========================================================================
// Helper: resolve a light's screen anchor from its position space
// (the four-mode mapping routes through the suite's centralized Positioning
// Mode component - EFX_Spatial_ScreenAnchor in Core/EchelonFX_RayTracingSpatial.fxh
// owns the View/Motion-Weighted/Screen semantics; Hybrid uses its dedicated
// anchor projection helper. Persistent motion/mouse offsets ride additively on the shared
// mapping, exactly like the accumulated EFX_Spatial_IntegrateMotionAnchor state
// the anchor pre-pass integrates below)
// ===========================================================================
float2 EFX_VL_LightAnchor(int space, float3 basePos, float2 anchorOffset,
                          float tanV, float tanH, float receiverDepth)
{
    // Receiver-Tangent mode blends the View and Screen projections from sampled depth.
    // The three established modes retain their original mapping exactly.
    const float2 baseUV = (space == 3)
        ? EFX_Spatial_HybridScreenAnchor(basePos, receiverDepth, tanV, tanH)
        : EFX_Spatial_ScreenAnchor(space, basePos, tanV, tanH);
    return baseUV + anchorOffset;
}

// ===========================================================================
// Helper: the unified occlusion march (one skeleton, three estimators)

//   impl 1: Standard Ray Tracing (binary evidence + the shared shell contract)
//   impl 2: Volumetric Raymarching (impl 1's visibility + Beer-Lambert
//           in-scattered scene-light collection)
// Returns the light's visibility in [0,1]; glow carries the volumetric
// implementation's collected scene light (0 for the other estimators).
// ===========================================================================
float EFX_VL_OcclusionMarch(
    float3 pixelPos, float3 lightPos,
    float rayLength, float tanV, float tanH,
    int impl, int steps, float stepScale, float jitterPhase,
    float thickness, float opticalDepth,
    out float3 glow)
{
    glow = 0.0.xxx;
    const float3 toLight = lightPos - pixelPos;
    const float dist = length(toLight);
    float visibility = 1.0;
    if (dist >= 0.001 && rayLength > 0.0 && steps > 0)
    {
    const float3 dir = toLight * rcp(max(dist, EFX_EPSILON));
    // The march reach: Ray Length is a multiplier of the pixel-to-light
    // distance (1.0 = the full path; > 1 probes past the light).
    const float marchLen = max(dist, 0.001) * rayLength;
    const float stepCountF = max((float)steps, 1.0);
    const float stepSpan = 1.0 / stepCountF;
    float blockedSum = 0.0;
    // Dynamic-bound [loop]: the bound is uniform-coherent (the adaptive
    // budget), so the loop renders identically without dead trips (the
    // suite's no-dynamic-continue policy keeps positive if-guards inside).
    float pathTransmittance = 1.0; // running extinction: a blocked step ends the path, an unblocked step attenuates it
    // Loop-invariant stride terms (the exponent and the per-step Beer-Lambert
    // share do not depend on the step).
    const float stepExp = (stepScale != 1.0) ? rcp(max(stepScale, 0.05)) : 1.0;
    const float stepT = exp2(-(opticalDepth * stepSpan) * 1.442695);
    const float sqrtStepT = sqrt(stepT);
    [loop] for (int s = 1; s <= steps; ++s)
    {
        // The step's sample fraction inside its stride: the midpoint offset
        // by the jitter phase, clamped into the stride (the shared march
        // taxonomy; jitterPhase 0 reproduces the shipped exact form). The
        // March Step Length exponent re-distributes the probes (1.0 keeps the
        // even spread bit-identically; below 1 pulls them toward the receiver,
        // above 1 stretches them toward the light).
        const float tmLinear = min(max((float)s * stepSpan - jitterPhase * stepSpan * 0.9, (float)(s - 1) * stepSpan), (float)s * stepSpan);
        const float tm = (stepScale != 1.0) ? pow(abs(max(tmLinear, EFX_EPSILON)), stepExp) : tmLinear;
        const float3 samplePos = pixelPos + dir * marchLen * tm;
        const float2 sampleUV = EFX_RT_ViewToUV(samplePos, tanV, tanH);
        if (sampleUV.x >= 0.0 && sampleUV.x <= 1.0 && sampleUV.y >= 0.0 && sampleUV.y <= 1.0)
        {
            const float sceneDepth = EFX_SampleDepth(sampleUV);
            // Both sceneDepth and samplePos.z are in normalized linearized
            // [0,1] depth space (EFX_RT_ViewPos sets z = depth). The 0.98
            // bias prevents self-occlusion from depth precision.
            const bool binary = sceneDepth < samplePos.z * 0.98;
            float blocked;
            if (impl == 0)
            {
                blocked = binary ? 1.0 : 0.0;
            }
            else
            {
                // The shell-blocked estimators: a blocker deeper than the
                // shell in front of the ray point fully occludes; inside the
                // shell band the shared EFX_RT_ShellBlocker contract returns
                // the partial transmittance for thin occluders and shallow
                // grazers. The shell depth is the self-occlusion guard here,
                // so the full block is keyed on it rather than on the binary
                // test's 2% bias: keying on both would leave every occluder
                // between the shell and the bias fully transparent while a
                // thinner one inside the shell still shaded partially. A
                // zero shell is the documented hard test (binary only).
                const float toward = samplePos.z - sceneDepth;
                const float shell = EFX_RT_ShellBlocker(samplePos.z, sceneDepth, thickness);
                blocked = (thickness > EFX_EPSILON)
                    ? ((toward >= thickness) ? 1.0 : shell)
                    : (binary ? 1.0 : 0.0);
            }
            blockedSum += blocked;
            if (impl == 2)
            {
                // The shell-screened in-scattered scene-light collection (the
                // shared PT methodology: unblocked steps gather the scene the
                // light shines through). A fully blocked step ends the path:
                // it gathers nothing and zeroes the running transmittance, so
                // no later step can add light behind the blocker.
                if (blocked < 1.0)
                    glow += EFX_SampleColor(sampleUV).rgb * (1.0 - blocked) * stepSpan * pathTransmittance * sqrtStepT;
                pathTransmittance *= stepT * (1.0 - blocked);
            }
        }
    }
    visibility = saturate(1.0 - blockedSum * rcp(stepCountF));
    }
    return visibility;
}

// ===========================================================================
// ===========================================================================
// Reduced-grid radial source gather. Only the 9/13/17/21 scene-source
// taps move to the coarse grid; receiver-sensitive operations remain full res.
float3 EFX_VL_LightShaftSource(
    float2 uv, float2 lightUV, float3 lightColor,
    float haloRadiusPixels, float rayReach,
    bool brightPass, float sourceThreshold, float sourceSoftKnee,
    float trackingStrength, float trackingStability,
    float trackingRadius, float trackingSmoothing,
    int qualityLadder)
{
    if (trackingStrength <= 0.0)
        return 0.0.xxx;
    const int tapCount = EFX_LightShaft_QualityTapCount(qualityLadder);
    float3 weightedRadiance = 0.0.xxx;
    float weightSum = 0.0;
    [loop]
    for (int i = 0; i < tapCount; ++i)
    {
        const float sampleT = ((float)i + 0.5) / (float)tapCount;
        const float2 sampleUV = EFX_LightShaft_RaySampleUV(
            lightUV, uv, sampleT * saturate(rayReach));
        float3 sampleRadiance = max(EFX_SampleColor(sampleUV).rgb, 0.0);
        if (brightPass)
            sampleRadiance = EFX_LightShaft_ExtractBrightSource(
                sampleRadiance, sourceThreshold, sourceSoftKnee);
        sampleRadiance *= EFX_LightShaft_TrackingPriorWeight(
            sampleUV, lightUV, trackingStability, trackingRadius,
            trackingSmoothing);
        const float2 emitterDelta =
            (sampleUV - lightUV) * float2(BUFFER_WIDTH, BUFFER_HEIGHT);
        const float emitterRadiusPixels = max(haloRadiusPixels * 0.12, 2.0);
        const float emitterFalloff = exp2(
            -dot(emitterDelta, emitterDelta)
            * rcp(max(2.0 * emitterRadiusPixels * emitterRadiusPixels
                     * 1.442695, 1.0)));
        sampleRadiance = max(
            sampleRadiance, max(lightColor, 0.0) * emitterFalloff);
        const float sampleWeight = lerp(1.0, 0.35, sampleT);
        weightedRadiance += sampleRadiance * sampleWeight;
        weightSum += sampleWeight;
    }
    return weightedRadiance / max(weightSum, 1.0e-5);
}

// Full-resolution receiver resolve: near-depth suppression, phase/extinction
// shaping and the exact receiver/light depth relationship stay in the shared core.
float3 EFX_VL_LightShaftField(
    float2 uv, float pixelDepth, float2 lightUV, float sourceDepth,
    float3 lightColor, float3 averagedRadiance, float curveStops,
    float nearDepthFloor, float anisotropy, float extinction,
    int qualityLadder, bool frameworkActive, float frameworkFov,
    int fovSource, float customFov, int fovAxis, float frameIndex)
{
    EFX_LightShaft_Settings settings;
    settings.curveStops = curveStops;
    settings.shaftNearDepthFloor = saturate(nearDepthFloor);
    settings.highlightNearDepthFloor = 0.0;
    settings.highlightQuality = qualityLadder;
    settings.highlightPixelScale = 1.0;
    settings.highlightDepthSensitivity = 0.0;
    settings.highlightSurfaceResponse = 0.0;
    settings.highlightStrength = 0.0;
    settings.highlightResponse = 0.0;
    settings.highlightSpread = 0.0;
    settings.highlightScattering = 0.0;
    settings.highlightThickness = 0.0;
    settings.highlightBlur = 0.0;
    settings.highlightBloom = 0.0;
    settings.highlightDepthBias = 0.0;
    settings.highlightDepthFalloff = 1.0;
    settings.highlightOcclusion = 0.5;
    settings.highlightGloss = 0.5;
    settings.highlightThreshold = 0.0;
    settings.occlusionThickness = 0.0;
    settings.occlusionDensity = 0.0;
    settings.occlusionBias = 0.0;
    settings.occlusionSteps = 0;
    settings.frameIndex = frameIndex;
    settings.tintColor = max(lightColor, 0.0);
    settings.tintMode = -1; // Retain Virtual Lights' original normalized light-color tint.
    settings.tintStrength = 1.0;
    settings.anisotropy = anisotropy;
    settings.extinction = max(extinction, 0.0);
    settings.frameworkActive = frameworkActive;
    settings.frameworkFov = frameworkFov;
    settings.fovSource = fovSource;
    settings.customFov = customFov;
    settings.fovAxis = fovAxis;
    return EFX_LightShaft_ResolveField(
        uv, pixelDepth, lightUV, sourceDepth, averagedRadiance,
        0.0, settings, false);
}

int EFX_VL_ResolvedResolution()
{
    const float4 fw0 = EFX_Kernel_Texel(0);
    const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_VL_FrameCount);
    // The framework resolution is consumed only while Resolution is Global.
    const float4 fw8 = (frameworkActive && EFX_VL_Resolution == EFX_KERNEL_RESOLUTION_GLOBAL)
        ? EFX_Kernel_Texel(8) : 0.0.xxxx;
    return EFX_Kernel_Resolution(EFX_VL_Resolution, frameworkActive, (int)fw8.y);
}

float4 EFX_VL_BuildDepthGuideHalf(float4 pos, float2 uv)
{
    const float2 px = ReShade::PixelSize;
    const int2 basePixel = (int2)pos.xy * 2;
    float minimumDepth = 1.0, maximumDepth = 0.0;
    float2 representativeOffset = 0.0.xx;
    [unroll] for (int y = 0; y < 2; ++y)
    {
        [unroll] for (int x = 0; x < 2; ++x)
        {
            const int2 sourcePixel = min(basePixel + int2(x, y), int2(BUFFER_WIDTH - 1, BUFFER_HEIGHT - 1));
            const float2 sampleUV = EFX_ClampUV((float2(sourcePixel) + 0.5) * px);
            const float sampleDepth = EFX_SampleDepth(sampleUV);
            maximumDepth = max(maximumDepth, sampleDepth);
            if (sampleDepth < minimumDepth)
            {
                minimumDepth = sampleDepth;
                representativeOffset = (sampleUV - uv) / px;
            }
        }
    }
    return float4(minimumDepth, representativeOffset, max(maximumDepth - minimumDepth, 0.0));
}

float4 EFX_VL_BuildDepthGuideQuarter(float4 pos, float2 uv)
{
    const float2 px = ReShade::PixelSize;
    const int2 basePixel = (int2)pos.xy * 4;
    float minimumDepth = 1.0, maximumDepth = 0.0;
    float2 representativeOffset = 0.0.xx;
    [loop] for (int y = 0; y < 4; ++y)
    {
        [loop] for (int x = 0; x < 4; ++x)
        {
            const int2 sourcePixel = min(basePixel + int2(x, y), int2(BUFFER_WIDTH - 1, BUFFER_HEIGHT - 1));
            const float2 sampleUV = EFX_ClampUV((float2(sourcePixel) + 0.5) * px);
            const float sampleDepth = EFX_SampleDepth(sampleUV);
            maximumDepth = max(maximumDepth, sampleDepth);
            if (sampleDepth < minimumDepth)
            {
                minimumDepth = sampleDepth;
                representativeOffset = (sampleUV - uv) / px;
            }
        }
    }
    return float4(minimumDepth, representativeOffset, max(maximumDepth - minimumDepth, 0.0));
}

float3 EFX_VL_SampleShaftSourceForLight(
    int lightIndex, float2 uv, float3 sourceColor, float3 localChroma,
    float tanV, float tanH, float timeSeconds, int qualityLadder,
    float2 anchor1, float2 anchor2, float2 anchor3)
{
    const bool enable = lightIndex == 0 ? EFX_VL_Light1Enable : lightIndex == 1 ? EFX_VL_Light2Enable : EFX_VL_Light3Enable;
    const float shaftsIntensity = lightIndex == 0 ? EFX_VL_Light1ShaftsIntensity : lightIndex == 1 ? EFX_VL_Light2ShaftsIntensity : EFX_VL_Light3ShaftsIntensity;
    const float trackingStrength = lightIndex == 0 ? EFX_VL_Light1ShaftsTrackingStrength : lightIndex == 1 ? EFX_VL_Light2ShaftsTrackingStrength : EFX_VL_Light3ShaftsTrackingStrength;
    const int sourceMode = clamp(lightIndex == 0 ? EFX_VL_Light1ShaftsSourceMode : lightIndex == 1 ? EFX_VL_Light2ShaftsSourceMode : EFX_VL_Light3ShaftsSourceMode, 0, 1);
    const float2 manualSourceUV = float2(
        lightIndex == 0 ? EFX_VL_Light1ShaftsManualX : lightIndex == 1 ? EFX_VL_Light2ShaftsManualX : EFX_VL_Light3ShaftsManualX,
        lightIndex == 0 ? EFX_VL_Light1ShaftsManualY : lightIndex == 1 ? EFX_VL_Light2ShaftsManualY : EFX_VL_Light3ShaftsManualY);
    const float trackingStability = lightIndex == 0 ? EFX_VL_Light1ShaftsTrackingStability : lightIndex == 1 ? EFX_VL_Light2ShaftsTrackingStability : EFX_VL_Light3ShaftsTrackingStability;
    const float trackingRadius = lightIndex == 0 ? EFX_VL_Light1ShaftsTrackingRadius : lightIndex == 1 ? EFX_VL_Light2ShaftsTrackingRadius : EFX_VL_Light3ShaftsTrackingRadius;
    const float trackingSmoothing = lightIndex == 0 ? EFX_VL_Light1ShaftsTrackingSmoothing : lightIndex == 1 ? EFX_VL_Light2ShaftsTrackingSmoothing : EFX_VL_Light3ShaftsTrackingSmoothing;
    float3 result = 0.0.xxx;
    if (enable && shaftsIntensity > 0.0 && trackingStrength > 0.0)
    {
        const int space = clamp(
            lightIndex == 0 ? EFX_VL_Light1Space
            : (lightIndex == 1 ? EFX_VL_Light2Space : EFX_VL_Light3Space),
            0, 3);
        const float3 basePosition = lightIndex == 0 ? EFX_VL_Light1Position : lightIndex == 1 ? EFX_VL_Light2Position : EFX_VL_Light3Position;
        const float bloom = lightIndex == 0 ? EFX_VL_Light1Bloom : lightIndex == 1 ? EFX_VL_Light2Bloom : EFX_VL_Light3Bloom;
        const float size = lightIndex == 0 ? EFX_VL_Light1Size : lightIndex == 1 ? EFX_VL_Light2Size : EFX_VL_Light3Size;
        const float scale = lightIndex == 0 ? EFX_VL_Light1Scale : lightIndex == 1 ? EFX_VL_Light2Scale : EFX_VL_Light3Scale;
        const int animMode = lightIndex == 0 ? EFX_VL_Light1AnimMode : lightIndex == 1 ? EFX_VL_Light2AnimMode : EFX_VL_Light3AnimMode;
        const float animSpeed = lightIndex == 0 ? EFX_VL_Light1AnimSpeed : lightIndex == 1 ? EFX_VL_Light2AnimSpeed : EFX_VL_Light3AnimSpeed;
        const float animStrength = lightIndex == 0 ? EFX_VL_Light1AnimStrength : lightIndex == 1 ? EFX_VL_Light2AnimStrength : EFX_VL_Light3AnimStrength;
        const float turbulence = lightIndex == 0 ? EFX_VL_Light1Turbulence : lightIndex == 1 ? EFX_VL_Light2Turbulence : EFX_VL_Light3Turbulence;
        const float gusts = lightIndex == 0 ? EFX_VL_Light1Gusts : lightIndex == 1 ? EFX_VL_Light2Gusts : EFX_VL_Light3Gusts;
        const bool brightPass = lightIndex == 0 ? EFX_VL_Light1ShaftsBrightPass : lightIndex == 1 ? EFX_VL_Light2ShaftsBrightPass : EFX_VL_Light3ShaftsBrightPass;
        const float threshold = lightIndex == 0 ? EFX_VL_Light1ShaftsThreshold : lightIndex == 1 ? EFX_VL_Light2ShaftsThreshold : EFX_VL_Light3ShaftsThreshold;
        const float softKnee = lightIndex == 0 ? EFX_VL_Light1ShaftsSoftKnee : lightIndex == 1 ? EFX_VL_Light2ShaftsSoftKnee : EFX_VL_Light3ShaftsSoftKnee;
        const float reach = lightIndex == 0 ? EFX_VL_Light1ShaftsReach : lightIndex == 1 ? EFX_VL_Light2ShaftsReach : EFX_VL_Light3ShaftsReach;
        const int colorPreset = lightIndex == 0 ? EFX_VL_Light1ColorPreset : lightIndex == 1 ? EFX_VL_Light2ColorPreset : EFX_VL_Light3ColorPreset;
        const float3 customColor = lightIndex == 0 ? EFX_VL_Light1Color : lightIndex == 1 ? EFX_VL_Light2Color : EFX_VL_Light3Color;
        const float3 naturalColor = lightIndex == 0 ? float3(1.0, 0.85, 0.6)
                                   : lightIndex == 1 ? float3(0.6, 0.8, 1.0)
                                                     : float3(1.0, 0.6, 0.8);
        const float3 color = EFX_ResolveColorPreset(colorPreset, naturalColor, customColor, sourceColor, localChroma);

        float3 animatedPosition;
        float animatedIntensity;
        EFX_VL_AnimateLight(animMode, animSpeed, animStrength, basePosition, 1.0,
            timeSeconds, turbulence, gusts, (float)(lightIndex + 1), animatedPosition, animatedIntensity);
        if (animatedIntensity > 0.0)
        {
            const float2 anchorOffset = lightIndex == 0 ? anchor1 : lightIndex == 1 ? anchor2 : anchor3;
            const float receiverDepth = (sourceMode == 0 && space == 3)
                ? EFX_SampleDepth(uv) : 0.0;
            const float2 anchorUV = sourceMode == 0
                ? EFX_VL_LightAnchor(space, animatedPosition, anchorOffset, tanV, tanH, receiverDepth)
                : 0.5.xx;
            const float2 shaftSourceUV = EFX_LightShaft_SourceUV(
                sourceMode, anchorUV, manualSourceUV);
            // The emitter follows the wider of the halo and the Light Size core.
            const float haloRadiusPixels = max(max(bloom, size) * scale, 0.001) * max(BUFFER_WIDTH, BUFFER_HEIGHT) * 0.5;
            result = EFX_VL_LightShaftSource(uv, shaftSourceUV, color, haloRadiusPixels, reach,
                brightPass, threshold, softKnee, trackingStrength, trackingStability,
                trackingRadius, trackingSmoothing, qualityLadder);
        }
    }
    return result;
}

bool EFX_VL_CoarseShaftsAllowed()
{
    const float4 fw0 = EFX_Kernel_Texel(0);
    const float4 fw2 = EFX_Kernel_Texel(2);
    const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_VL_FrameCount);
    const int debugMode = EFX_Kernel_Debug(EFX_VL_Debug, frameworkActive, (int)fw2.a);
    const int blendMode = EFX_Kernel_PickI(EFX_VL_OverrideBlend, EFX_VL_Blend,
        frameworkActive, (int)fw2.x, EFX_KERNEL_BLEND_MODE);
    const bool anyShafts =
        (EFX_VL_Light1Enable && EFX_VL_Light1ShaftsIntensity > 0.0 && EFX_VL_Light1ShaftsTrackingStrength > 0.0)
        || (EFX_VL_Light2Enable && EFX_VL_Light2ShaftsIntensity > 0.0 && EFX_VL_Light2ShaftsTrackingStrength > 0.0)
        || (EFX_VL_Light3Enable && EFX_VL_Light3ShaftsIntensity > 0.0 && EFX_VL_Light3ShaftsTrackingStrength > 0.0);
    return EFX_VL_Enable && anyShafts && debugMode == 0 && blendMode == EFX_KERNEL_BLEND_MODE;
}

// Helper: one virtual light's contribution at a pixel (the shared
// implementation consumed identically by all three lights)
// ===========================================================================
void EFX_VL_EvaluateLight(
    int lightIndex, bool enable, int space, float3 basePos, float2 anchorOffset,
    float3 color, float intensity, float size, float bloom, float scale,
    float3 coarseShaftSource, bool coarseShaftSourceValid,
    float softness, float luminescence, float attenuation,
    float brightThreshold, float lightingContrast,
    int lightingCurve, float contrastPivotOffset,
    float luminanceResponse, float ambientResponse,
    float scattering, float glow, float anisotropy, float depthPerception,
    float highlights, float highlightThreshold, float highlightSpread, float highlightScattering,
    float highlightThickness, float highlightOcclusion, float highlightGloss,
    float highlightBloom, float highlightBlur,
    float highlightDepthBias, float highlightFalloff,
    float highlightDepthSensitivity, float highlightSurfaceResponse,
    EFX_Highlight_EdgeCache highlightEdgeCache,
    float shaftsIntensity, float shaftsReach, float shaftsCurve, float shaftsAnisotropy,
    bool shaftsBrightPass, float shaftsThreshold, float shaftsSoftKnee,
    float shaftsNearDepthFloor, float shaftsExtinction,
    int animMode, float animSpeed, float animStrength,
    bool highlightDepthUsable,
    float2 uv, float3 pixelPos, float pixelDepth,
    float tanV, float tanH,
    int qualityLadder, bool frameworkActive, float frameworkFov,
    int fovSource, float customFov, int fovAxis,
    int impl, int steps, float rayLength, float stepScale, float jitterPhase,
    float thickness, float opticalDepth, float atmosphericPerspective,
    float sceneLuma, float timeSeconds, float turbulence, float gusts, float seed,
    float colorAdaptation, float colorScattering, float ambientColorResponse,
    float atmosphericTint, float saturation, float surfaceResponse,
    float3 sceneColor, float3 dominantChroma,
    float3 envChroma, float envLuma, bool envValid,
    bool occlusionDebugKeepAlive,
    out float3 fieldOut, out float presenceOut,
    out float visibilityOut, out float3 glowOut)
{
    space = clamp(space, 0, 3);
    fieldOut = 0.0.xxx;
    presenceOut = 0.0;
    visibilityOut = 1.0;
    glowOut = 0.0.xxx;
    const float shaftTrackingStrength = lightIndex == 0 ? EFX_VL_Light1ShaftsTrackingStrength
        : lightIndex == 1 ? EFX_VL_Light2ShaftsTrackingStrength : EFX_VL_Light3ShaftsTrackingStrength;
    const int shaftSourceMode = clamp(lightIndex == 0 ? EFX_VL_Light1ShaftsSourceMode
        : lightIndex == 1 ? EFX_VL_Light2ShaftsSourceMode : EFX_VL_Light3ShaftsSourceMode, 0, 1);
    const float2 shaftManualSourceUV = float2(
        lightIndex == 0 ? EFX_VL_Light1ShaftsManualX : lightIndex == 1 ? EFX_VL_Light2ShaftsManualX : EFX_VL_Light3ShaftsManualX,
        lightIndex == 0 ? EFX_VL_Light1ShaftsManualY : lightIndex == 1 ? EFX_VL_Light2ShaftsManualY : EFX_VL_Light3ShaftsManualY);
    const float shaftTrackingStability = lightIndex == 0 ? EFX_VL_Light1ShaftsTrackingStability
        : lightIndex == 1 ? EFX_VL_Light2ShaftsTrackingStability : EFX_VL_Light3ShaftsTrackingStability;
    const float shaftTrackingRadius = lightIndex == 0 ? EFX_VL_Light1ShaftsTrackingRadius
        : lightIndex == 1 ? EFX_VL_Light2ShaftsTrackingRadius : EFX_VL_Light3ShaftsTrackingRadius;
    const float shaftTrackingSmoothing = lightIndex == 0 ? EFX_VL_Light1ShaftsTrackingSmoothing
        : lightIndex == 1 ? EFX_VL_Light2ShaftsTrackingSmoothing : EFX_VL_Light3ShaftsTrackingSmoothing;
    // Main emission, shafts and silhouette highlights are independent
    // contribution systems. Keep their zero-value gates explicit so an
    // inactive subsystem performs no work, while shafts/highlights can still
    // evaluate when the main Light Intensity is zero.
    const bool mainLightActive = intensity > 0.0;
    const bool shaftsActive = shaftsIntensity > 0.0 && shaftTrackingStrength > 0.0;
    const bool highlightsActive = (highlights > 0.0 || highlightBloom > 0.0);
    if (!enable || (!mainLightActive && !shaftsActive && !highlightsActive))
        return;

    // Run animation against the main intensity when it is enabled. Otherwise
    // use unit amplitude and normalize the result so pulse/gust animation
    // continues to modulate independent shafts/highlights without inheriting
    // the main Light Intensity slider.
    const float animationBaseIntensity = mainLightActive ? intensity : 1.0;
    float3 animPos;
    float animInt;
    EFX_VL_AnimateLight(animMode, animSpeed, animStrength, basePos,
                        animationBaseIntensity, timeSeconds, turbulence,
                        gusts, seed, animPos, animInt);
    if (animInt <= 0.0)
        return;
    const float animationResponse = animInt / max(animationBaseIntensity, EFX_EPSILON);

    // The screen anchor (the motion-anchor offset only shifts the anchor while
    // the light is motion-anchored; the offset already carries the response
    // scaling from the integration pass, so it is consumed unscaled here -
    // scaling it again would square the response and make the slider jump
    // the light whenever it changes).
    const float2 anchorUV = EFX_VL_LightAnchor(
        space, animPos, anchorOffset, tanV, tanH, pixelDepth);
    // The light's view-space position: reconstructed from the anchor at the
    // light's own depth plane (the march marches toward this point).
    const float lz = max(animPos.z, 0.01);
    const float3 lightPos = EFX_RT_ViewPos(anchorUV, lz, tanV, tanH);

    // Spatial response: the core disc (Light Size) and the wide bloom halo
    // (Bloom Radius), both scaled by the Positioning Scale.
    const float2 delta = uv - anchorUV;
    const float screenDist = length(delta * float2(BUFFER_WIDTH, BUFFER_HEIGHT));
    const float maxDim = max(BUFFER_WIDTH, BUFFER_HEIGHT);
    const float coreRadiusPx = max(size * scale, 0.0) * maxDim * 0.5;
    const float haloRadiusPx = max(bloom * scale, 0.001) * maxDim * 0.5;
    const float haloWeight = exp(-(screenDist * screenDist) * rcp(2.0 * haloRadiusPx * haloRadiusPx + EFX_EPSILON));
    const float haloSoft = smoothstep(0.0, max(softness, 0.01), haloWeight);
    float coreMask = 0.0;
    if (coreRadiusPx > 0.0)
    {
        // The core disc with the softness-shaped penumbra (edge0 stays below
        // edge1 for every softness value, so the smoothstep is never
        // degenerate).
        const float inner = coreRadiusPx * (1.0 - saturate(softness) * 0.95);
        coreMask = 1.0 - smoothstep(inner, max(coreRadiusPx, inner + 0.01), screenDist);
    }
    const float spatial = max(coreMask, haloSoft);

    // Distance attenuation (the inverse falloff over view-space distance).
    float falloff = 1.0;
    [branch] if (attenuation > 0.0)
    {
        const float viewDist = length(lightPos - pixelPos);
        falloff = 1.0 / (1.0 + viewDist * max(attenuation, 0.0));
    }

    // Depth perception: the shared depth-band attenuation around the light's
    // own depth plane (0 keeps the default depth-uniform glow).
    float depthBand = 1.0;
    [branch] if (depthPerception > 0.0)
    {
        const float bandSpan = 0.25;
        depthBand = 1.0 - smoothstep(0.0, bandSpan, abs(pixelDepth - lz));
        depthBand = lerp(1.0, depthBand, saturate(depthPerception));
    }

    // Atmospheric Perspective (the shared Volumetric Fog law, the same
    // span-normalized aerial-perspective response the fog's luminous
    // scattering applies): the light's glow builds toward the far end of its
    // own depth span - the depth plane lz is the span anchor (0 = camera,
    // 1 = far plane), so a light near the camera plane keeps little
    // atmospheric glow while a deep light carries the full response. 0 (the
    // default) resolves the neutral 1.0 factor, bit-identical.
    float atmosFade = 1.0;
    [branch] if (atmosphericPerspective > 0.0)
        atmosFade = lerp(1.0, saturate(lz), saturate(atmosphericPerspective));

    // Occlusion: the unified march toward the light anchor. The march folds
    // out where the light's spatial footprint is provably negligible. The
    // halo is a Gaussian tail that never reaches exactly zero in float, so
    // the 1e-4 floor bounds the discarded contribution to 0.01% of the light's
    // emission (far below one 8-bit step) while removing the up-to-steps
    // depth fetches + view-space projections for the large majority of
    // pixels outside the core/bloom footprint. The occlusion diagnostic
    // view keeps its per-light readout truthful everywhere (the debug-9
    // keep-alive exemption).
    float3 marchGlow = 0.0.xxx;
    float occ = 1.0;
    const float marchRayLength = (rayLength > 0.0)
        ? rayLength : ((shaftsActive || highlightsActive) ? 1.0 : 0.0);
    // Shaft-only pixels reuse the existing visibility march. When Framework
    // RT is off, a unit-length binary march still prevents unoccluded beams.
    if (marchRayLength > 0.0 && steps > 0
        && (spatial > 1.0e-4 || shaftsActive || highlightsActive
            || occlusionDebugKeepAlive))
        occ = EFX_VL_OcclusionMarch(pixelPos, lightPos, marchRayLength, tanV, tanH,
                                    impl, steps, stepScale, jitterPhase, thickness,
                                    opticalDepth, marchGlow);
    visibilityOut = occ;

    // Scene response (THIS light's own, the former shared "Virtual Lights:
    // Scene Response" section dissolved into the per-light Lighting
    // configurations): the brightness gate, the ambient-lift boost and the
    // Henyey-Greenstein phase shaping resolve from THIS light's own
    // Brightness Threshold / Luminance Response / Ambient Response /
    // Anisotropy controls through the shared EFX_VCore_ cores (the same
    // luminance/phase law the Volumetric Fog / Dust lighting chains consume;
    // zero-cost at the neutral settings). The resolved lumResponse below is
    // the light's LUMINANCE RESPONSE VERDICT - it scales the contribution
    // weight AND, further down, gates this light's Shaft Highlight edge-boost
    // (the scene-luminescence linkage).
    const float lightGate = EFX_VCore_AdvancedContrastResponse(
        EFX_VCore_BrightnessGate(sceneLuma, brightThreshold),
        lightingContrast, lightingCurve, contrastPivotOffset, 0.0, 0.0);
    const float ambientBoost = 1.0 + lightGate * saturate(ambientResponse) * max(luminanceResponse, 0.0);
    float lumResponse = lerp(1.0, lightGate, saturate(luminescence));
    lumResponse = EFX_VCore_HGLightResponse(sceneLuma, lumResponse, anisotropy);

    // The raw product drives the emission (so Intensity above 1 and the
    // pulse / gust surges can lift it); the presence copy below is the
    // 0..1 gate.
    const float weight = mainLightActive
        ? animInt * spatial * occ * lumResponse * ambientBoost
          * falloff * depthBand * atmosFade
        : 0.0;
    // Presence marks pixels that actually emit: a light whose core and halo
    // are both zero (Light Size 0 and Scattering Intensity 0) must not open
    // the local CA / grain / artistic-blend region around an invisible source.
    presenceOut = (max(coreMask, haloSoft * max(scattering, 0.0) * max(glow, 0.0)) > 0.0) ? saturate(weight) : 0.0;
    // The halo carries the in-scattered glow energy: Scattering Intensity
    // (the atmospheric medium's response, which also scales the volumetric
    // in-scatter below) times the light's independent Glow multiplier (the
    // direct bloom read, decoupled from the volumetric in-scatter); at the
    // default Glow 1.0 the rendered footprint equals the calibrated one
    // bit-identically (the product collapses to exactly Scattering). The
    // Light Size core is unaffected - it models the source disc.
    const float spatialGlow = max(coreMask, haloSoft * max(scattering, 0.0) * max(glow, 0.0));
    fieldOut = color * weight * spatialGlow * rcp(max(spatial, EFX_EPSILON));
    // The volumetric implementation's collected scene light (the in-scatter
    // along the receiver-to-light path), scaled by the light's own presence
    // and its own scattering intensity.
    [branch] if (impl == 2)
        glowOut = marchGlow * weight * max(scattering, 0.0) * 0.5;

    // Shafts extend beyond the local Gaussian halo but remain gated by this
    // light's visible path, animated intensity and atmospheric response.
    if (shaftsActive)
    {
        const float shaftVisibility = saturate(
            animationResponse * occ * lumResponse * ambientBoost
            * falloff * depthBand * atmosFade);
        if (shaftVisibility > 0.0)
        {
            const float2 shaftSourceUV = EFX_LightShaft_SourceUV(
                shaftSourceMode, anchorUV, shaftManualSourceUV);
            const float3 shaftSource = coarseShaftSourceValid
                ? coarseShaftSource
                : EFX_VL_LightShaftSource(
                    uv, shaftSourceUV, color, max(haloRadiusPx, coreRadiusPx), shaftsReach,
                    shaftsBrightPass, shaftsThreshold, shaftsSoftKnee,
                    shaftTrackingStrength, shaftTrackingStability,
                    shaftTrackingRadius, shaftTrackingSmoothing, qualityLadder);
            const float shaftSourceDepth =
                (shaftSourceMode == 1
                 && (abs(shaftsAnisotropy) > 1.0e-5 || shaftsExtinction > 0.0))
                ? EFX_SampleDepth(shaftSourceUV) : lz;
            const float3 shaftRadiance = EFX_VL_LightShaftField(
                uv, pixelDepth, shaftSourceUV, shaftSourceDepth, color, shaftSource,
                shaftsCurve, shaftsNearDepthFloor, shaftsAnisotropy,
                shaftsExtinction, qualityLadder, frameworkActive,
                frameworkFov, fovSource, customFov, fovAxis,
                (float)EFX_VL_FrameCount);
            const float3 shaftContribution =
                shaftRadiance * (shaftVisibility * shaftsIntensity * shaftTrackingStrength);
            fieldOut += shaftContribution;
            presenceOut = max(presenceOut, saturate(EFX_Luma(shaftContribution)));
        }
    }

    // Highlight activation is independent of the main emission and
    // shaft intensity. The existing edge boost remains multiplicative when
    // a light field exists; when it does not, the same edge response becomes
    // a separately gated additive highlight contribution.
    const float highlightVisibility = saturate(
        animationResponse * occ * lumResponse * ambientBoost
        * falloff * depthBand * atmosFade);
    if (highlightsActive && highlightDepthUsable && highlightVisibility > 0.0)
    {
        const EFX_Highlight_EdgeSample highlightEdge =
            EFX_Highlight_SampleEdge(
                uv, pixelDepth, highlightSpread, highlightThickness,
                highlightBlur, highlightBloom, qualityLadder,
                highlightSurfaceResponse, tanV, tanH, 1.0,
                highlightEdgeCache.axialDepths,
                highlightEdgeCache.diagonalDepths,
                highlightEdgeCache.quality);
        const float existingEmissionLuma = EFX_Luma(fieldOut + glowOut);
        const float highlightReferenceLuma = max(
            existingEmissionLuma, EFX_Luma(color) * highlightVisibility);
        const float highlightBoost = EFX_Highlight_BoostFactor(
            highlightEdge.magnitude, highlightReferenceLuma,
            highlights, highlightScattering, highlightDepthBias,
            highlightFalloff, pixelDepth, saturate(lumResponse), 1.0,
            highlightEdge.occluderSide, highlightOcclusion, highlightGloss,
            highlightEdge.bloomMagnitude, highlightBloom, highlightThreshold,
            highlightDepthSensitivity, highlightEdge.viewNormal,
            lightPos - pixelPos, highlightSurfaceResponse);
        if (existingEmissionLuma > EFX_EPSILON)
        {
            fieldOut *= highlightBoost;
            glowOut *= highlightBoost;
        }
        else
        {
            // Highlights and Secondary Edge Glow can now emit on their own
            // even when the main Light Intensity and Shaft Intensity are 0.
            const float3 independentHighlight = color
                * (highlightVisibility * max(highlightBoost - 1.0, 0.0));
            fieldOut += independentHighlight;
            presenceOut = max(presenceOut,
                              saturate(EFX_Luma(independentHighlight)));
        }
    }

    // --- THIS light's atmospheric coloring (the Volumetric Fog / Dust
    //     color-post-process laws, sourced from the suite's shared core
    //     color systems) ---
    // Applied to THIS light's own emission (the resolved field plus its
    // volumetric in-scatter) in the shared color-chain order: the chroma
    // adaptation first (the palette coupling to the scene's dominant light
    // chromaticity), then the ambient environmental coloration, then the
    // luminance-driven scattering tint, then the chroma shaping, and
    // finally the surface response (the albedo-modulated illumination - the
    // light re-weighted by the surface it lands on). The environment
    // estimates themselves are fetched ONCE per pixel in the main pass (the
    // shared EFX_VCore_AmbientColor ring and the shared EFX_VCore_
    // DominantChroma ring) and ride in here, so three per-light blends cost
    // the shared gathers; while no light carries a response the gathers are
    // skipped entirely in the main pass. At the neutral defaults (Color
    // Adaptation 0, Ambient Color Response 0, Color Scattering 0,
    // Saturation 1.0, Surface Response 0) only the tint stage applies, as
    // the shared chain does at its defaults (bit-identical).
    float3 emission = fieldOut + glowOut;
    [branch] if (colorAdaptation > 0.0)
    {
        // The chroma adaptation (the shared EFX_VCore_ColorAdaptation law:
        // the emission couples toward the scene's dominant light
        // chromaticity, luminance preserved - on top of any Color Preset).
        emission = EFX_VCore_ColorAdaptation(emission, dominantChroma, colorAdaptation);
    }
    if (ambientColorResponse > 0.0 && envValid)
    {
        // The bounded ambient re-weighting (the Fog/Dust law: the emission's
        // chroma re-weighted by the environment's per-unit-luma chroma with
        // its brightness coupled to the ambient light level).
        const float3 ambientField = saturate(emission * envChroma * saturate(0.5 + envLuma));
        emission = lerp(emission, ambientField, saturate(ambientColorResponse));
    }
    [branch] if (atmosphericTint > 0.0)
        emission = EFX_VCore_AtmosphericTint(emission, pixelDepth, atmosphericTint);
    [branch] if (colorScattering > 0.0)
        emission = EFX_VCore_ScatteringTint(emission, sceneLuma, colorScattering);
    [branch] if (saturation != 1.0)
    {
        // The chroma shaping (max instead of saturate: the slider spans
        // [0, 2] and values above 1 exaggerate the resolved chroma).
        emission = lerp(EFX_Luma(emission).xxx, emission, max(saturation, 0.0));
    }
    [branch] if (surfaceResponse > 0.0)
    {
        // The surface interaction (the shared EFX_VCore_SurfaceTint law):
        // the emission re-weighted by the surface's own reflectance, so the
        // light illuminates the scene's palette instead of painting over it.
        emission = EFX_VCore_SurfaceTint(emission, sceneColor, surfaceResponse);
    }
    fieldOut = emission;
    glowOut = 0.0.xxx;
    return;
}

// ===========================================================================
// Motion-anchor integration pre-pass (one texel per light)
// ===========================================================================
// Resolve one aspect-correct camera projection for positioning and ray reconstruction.
// The Framework publishes a vertical FOV; the local axis selector is used
// only for Custom or when the Framework is inactive.
void EFX_VL_CameraTangentPair(bool frameworkActive, float frameworkFov,
                              out float tanV, out float tanH)
{
    EFX_CameraProjection_TangentPair(
        frameworkActive, frameworkFov,
        EFX_VL_FOVSource, EFX_VL_FieldOfView,
        EFX_VL_FieldOfViewAxis, tanV, tanH);
}

float4 EFX_VL_AnchorPS(float4 pos : SV_Position) : SV_Target
{
    const int idx = (int)floor(pos.x);
    const float4 old = tex2Dlod(EFX_VL_AnchorHistSampler,
                                float4(((float)idx + 0.5) / 3.0, 0.5, 0.0, 0.0));
    // Resolve each slot's state; each light has independent movement response.
    bool enabled; int space; float3 basePos; float response;
    float intensity; float shaftsIntensity; float shaftTrackingStrength; int shaftSourceMode;
    float highlights; float highlightBloom;
    if (idx == 0)
    {
        enabled = EFX_VL_Light1Enable; space = EFX_VL_Light1Space;
        basePos = EFX_VL_Light1Position; response = EFX_VL_Light1CameraResponse;
        intensity = EFX_VL_Light1Intensity; shaftsIntensity = EFX_VL_Light1ShaftsIntensity;
        shaftTrackingStrength = EFX_VL_Light1ShaftsTrackingStrength;
        shaftSourceMode = EFX_VL_Light1ShaftsSourceMode;
        highlights = EFX_VL_Light1Highlights; highlightBloom = EFX_VL_Light1HighlightBloom;
    }
    else if (idx == 1)
    {
        enabled = EFX_VL_Light2Enable; space = EFX_VL_Light2Space;
        basePos = EFX_VL_Light2Position; response = EFX_VL_Light2CameraResponse;
        intensity = EFX_VL_Light2Intensity; shaftsIntensity = EFX_VL_Light2ShaftsIntensity;
        shaftTrackingStrength = EFX_VL_Light2ShaftsTrackingStrength;
        shaftSourceMode = EFX_VL_Light2ShaftsSourceMode;
        highlights = EFX_VL_Light2Highlights; highlightBloom = EFX_VL_Light2HighlightBloom;
    }
    else
    {
        enabled = EFX_VL_Light3Enable; space = EFX_VL_Light3Space;
        basePos = EFX_VL_Light3Position; response = EFX_VL_Light3CameraResponse;
        intensity = EFX_VL_Light3Intensity; shaftsIntensity = EFX_VL_Light3ShaftsIntensity;
        shaftTrackingStrength = EFX_VL_Light3ShaftsTrackingStrength;
        shaftSourceMode = EFX_VL_Light3ShaftsSourceMode;
        highlights = EFX_VL_Light3Highlights; highlightBloom = EFX_VL_Light3HighlightBloom;
    }
    // Invalid stored selectors safely degrade to View Space. A light with
    // only shafts or highlights enabled still needs its independent camera
    // anchor; fully inactive or zero-response lights skip motion/depth reads.
    space = clamp(space, 0, 3);
    const bool lightContributionActive = intensity > 0.0
        || (shaftsIntensity > 0.0 && shaftTrackingStrength > 0.0 && shaftSourceMode == 0)
        || highlights > 0.0 || highlightBloom > 0.0;
    if (!EFX_VL_Enable || !enabled || !lightContributionActive || response <= 0.0)
        return float4(0.0, 0.0, (float)space, EFX_FrameTag(EFX_VL_FrameCount));
    // The framework's resolved camera FOV (the same resolution the main pass
    // applies; the local override and the framework global route identically).
    // The verdict is the freshness-aware canonical form: the texel 0 magic
    // alone persists after the framework technique is disabled, so the
    // magic-only form kept integrating the anchors against the stale
    // published FOV instead of reverting to the local override.
    float4 fw0 = EFX_Kernel_Texel(0);
    const bool fwActive = EFX_Kernel_FrameworkActive(fw0, EFX_VL_FrameCount);
    const float4 fw7Fov = (fwActive && EFX_VL_FOVSource == 0)
        ? EFX_Kernel_Texel(7) : 0.0.xxxx;
    float tanV, tanH;
    EFX_VL_CameraTangentPair(fwActive, fw7Fov.z, tanV, tanH);
    // The current integrated anchor (base + accumulated offset).
    const float lz = max(basePos.z, 0.01);
    const float3 baseView = float3(basePos.x * tanH * lz, basePos.y * tanV * lz, lz);
    const float2 viewAnchorUV = EFX_ClampUV(EFX_RT_ViewToUV(baseView, tanV, tanH));
    const float baseAnchorDepth = (space == 0 || space == 3)
        ? EFX_SampleDepth(viewAnchorUV) : 0.0;
    const float2 baseAnchorUV = (space == 2)
        ? EFX_Spatial_ScreenAnchor(2, basePos, tanV, tanH)
        : ((space == 3)
            ? EFX_Spatial_HybridScreenAnchor(basePos, baseAnchorDepth, tanV, tanH)
            : viewAnchorUV);
    const int previousFrame = EFX_PreviousFrameIndex(EFX_VL_FrameCount);
    // Tag AND epoch freshness (the suite-wide history contract): the tag
    // alone re-matches every EFX_FRAME_TAG_PERIOD frames, which would
    // resurrect an anchor record left behind when this effect was disabled
    // for exactly that window; the epoch term closes it. .z packs the
    // stored space (x4096) with the tag; .a carries the epoch.
    const float storedSpace = floor(old.z * (1.0 / 4096.0));
    const float storedTag = old.z - storedSpace * 4096.0;
    const bool anchorHistoryFresh = EFX_VL_FrameCount > 1
        && abs(storedTag - EFX_FrameTag(previousFrame)) < 0.25
        && abs(old.a - EFX_FrameEpoch(previousFrame)) < 0.25
        && abs(storedSpace - (float)space) < 0.25;
    const float2 accumulatedOffset = anchorHistoryFresh ? old.xy : 0.0.xx;
    const float2 anchorUV = EFX_ClampUV(baseAnchorUV + accumulatedOffset);
    const float anchorDepth = (space == 0 || space == 3)
        ? EFX_SampleDepth(anchorUV) : 0.0;
    float3 mouseOffsetPerDepth = 0.0.xxx;
    if (space == 0 || space == 3)
        mouseOffsetPerDepth = EFX_Spatial_HybridMouseOffsetPerDepthRefined(
            tanV, tanH, response);
    // Integrate the published camera-motion field (motion.rg points to the
    // previous-frame source location, so the content's per-frame shift is
    // -rg; the motion-anchored light follows it, scaled by the response).
    // The bounded accumulator step routes through the suite's centralized
    // EFX_Spatial_IntegrateMotionAnchor component in Core/EchelonFX_RayTracingSpatial.fxh
    // (the same bounded step every texture-integrated Motion-Weighted screen anchor in
    // the suite consumes: counter-shift by the sampled vector, the response
    // applied once at integration time, the +-2 clamp).
    float4 motion = 0.0.xxxx;
    bool motionTrusted = false;
    const bool motionNeeded = (space == 1 || space == 2 || space == 3);
    if (motionNeeded && EFX_Motion_Published(EFX_VL_FrameCount))
    {
        motion = EFX_Motion_Sample(anchorUV);
        motionTrusted = EFX_Motion_IsValid(motion)
            && (!EFX_VL_OverrideMotion
                || EFX_Motion_Confidence(motion) >= EFX_VL_MotionConfidence);
    }
    const float confidence = EFX_Motion_Confidence(motion);
    float2 acc = 0.0.xx;
    if (space == 0)
    {
        acc = EFX_Spatial_IntegrateHybridAnchor(
            accumulatedOffset, 0.0.xx, false, response,
            anchorUV, anchorDepth, mouseOffsetPerDepth, tanV, tanH);
    }
    else if (space == 1)
    {
        const float motionWeight = EFX_CameraProjection_MotionWeightedFactor(
            confidence, EFX_Motion_VelocityPixels(motion));
        acc = EFX_Spatial_IntegrateMotionAnchor(
            accumulatedOffset, motion.rg * motionWeight, motionTrusted, response);
    }
    else if (space == 2)
    {
        acc = EFX_Spatial_IntegrateScreenAnchor(
            accumulatedOffset, motion.rg, motionTrusted, confidence, response);
    }
    else
    {
        const float motionWeight = EFX_CameraProjection_MotionWeightedFactor(
            confidence, EFX_Motion_VelocityPixels(motion));
        acc = EFX_Spatial_IntegrateHybridAnchor(
            accumulatedOffset, motion.rg * motionWeight, motionTrusted, response,
            anchorUV, anchorDepth, mouseOffsetPerDepth, tanV, tanH);
    }
    // .z packs space (x4096) + tag; .a carries the epoch (exact in fp32 -
    // see the texture declaration above).
    return float4(acc, (float)space * 4096.0 + EFX_FrameTag(EFX_VL_FrameCount),
                  EFX_FrameEpoch(EFX_VL_FrameCount));
}

// ===========================================================================
// History save pass (the ping-pong copy: current -> history)
// ===========================================================================
float4 EFX_VL_AnchorSavePS(float4 pos : SV_Position) : SV_Target
{
    const int idx = (int)floor(pos.x);
    return tex2Dlod(EFX_VL_AnchorSampler, float4(((float)idx + 0.5) / 3.0, 0.5, 0.0, 0.0));
}

// ===========================================================================
// Main pixel shader
// ===========================================================================
void EFX_VL_CompositeBody(float4 pos, float2 uv, out float4 compositeOut, out float compositeDepth,
                           out float4 sampledSource)
{
    float4 src = EFX_SampleColor(uv);
    compositeOut = src;
    compositeDepth = 1.0;
    sampledSource = src;

    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW1 = EFX_Kernel_Texel(1);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_VL_FrameCount);

    const EFX_DepthState depthState = EFX_Kernel_DepthState(
        EFX_VL_OverrideDepth, EFX_VL_DepthLayer, EFX_VL_DepthNear, EFX_VL_DepthFar,
        EFX_VL_DepthCull, EFX_VL_DepthAvailable, EFX_FWActive, EFX_FW0, EFX_FW1);
    const int   blendMode = EFX_Kernel_PickI(EFX_VL_OverrideBlend, EFX_VL_Blend,   EFX_FWActive, (int)EFX_FW2.x, EFX_KERNEL_BLEND_MODE);
    const float opacity   = EFX_Kernel_PickF(EFX_VL_OverrideBlend, EFX_VL_Opacity, EFX_FWActive,      EFX_FW2.y, EFX_KERNEL_OPACITY);
    const int   quality   = EFX_Kernel_Quality(EFX_VL_Quality, EFX_FWActive, (int)EFX_FW2.z, EFX_KERNEL_QUALITY);
    int   debugMode = EFX_Kernel_Debug(EFX_VL_Debug, EFX_FWActive, (int)EFX_FW2.a);
    // Resolve screenshot state once. The cached value is shared by every
    // diagnostic-output path below and, when required, the global adaptive
    // frame-time budget. Normal rendering avoids this control-texture read.
    const bool screenshotStateNeeded = debugMode >= 2 && EFX_FWActive;
    float4 fw9 = screenshotStateNeeded
        ? EFX_Kernel_Texel(9) : float4(1.0, 0.0, 0.5, 0.0);
    if (screenshotStateNeeded && fw9.w > 0.5)
        debugMode = 0;

    // Resolve activity before optional effect-local controls. Inactive lights
    // cannot consume local grain, DD or lens-profile state outside diagnostics.
    const bool effectActive = EFX_VL_Enable
        && (EFX_VL_Light1Enable || EFX_VL_Light2Enable || EFX_VL_Light3Enable);
    // Only override-off diagnostic previews need the Framework DD control pair.
    // Local override mode reads local sliders; normal override-off output has
    // already inherited the Framework's full-screen processing.
    // Texel 4 feeds the override-off shared preview AND the local override's
    // Global sampling entry (the resolver's two-hop reads the framework
    // sampling tier from texel 4.w in that combination, so zeroing it would
    // silently demote the local Global entry to the Performance tier). Texel
    // 5 is never consumed under the override (every texel-5 field routes to
    // the local controls).
    const bool ddLocalGlobalSampling = EFX_VL_OverrideDD && EFX_FWActive
        && clamp(EFX_VL_DebandSampling, 0, EFX_QUALITY_GLOBAL) == EFX_QUALITY_GLOBAL;
    const bool ddNeedsFramework = !EFX_VL_OverrideDD
        && (debugMode >= 10 && debugMode <= 12)
        && (!effectActive || depthState.usable);
    float4 EFX_FW4 = (ddNeedsFramework || ddLocalGlobalSampling)
                   ? EFX_Kernel_Texel(4) : 0.0.xxxx;
    float4 EFX_FW5 = ddNeedsFramework ? EFX_Kernel_Texel(5) : 0.0.xxxx;
    // FilmGrainDelta is an exact zero with Override Film Grain off. With the
    // override on, GrainState is resolved entirely from local controls.
    float4 EFX_FW10 = 0.0.xxxx;
    float4 EFX_FW11 = 0.0.xxxx;
    const EFX_GrainState grainState = EFX_Kernel_GrainState(EFX_VL_OverrideGrain, EFX_VL_Grain, EFX_VL_GrainAmount, EFX_VL_GrainSize,
                                                            EFX_VL_GrainAnchor, EFX_VL_GrainShadowReach, EFX_VL_GrainHighlightReach,
                                                            EFX_VL_GrainDecorrelation, EFX_VL_GrainAnimationSpeed, EFX_FWActive, EFX_FW10, EFX_FW11);
    const EFX_DebandDitherState ddState = EFX_Kernel_DebandDitherState(
        EFX_VL_OverrideDD, EFX_VL_DebandMode, EFX_VL_DebandStrength, EFX_VL_DebandThreshold,
        EFX_VL_DebandSampling, EFX_VL_DitherMode, EFX_VL_DitherStrength, EFX_VL_OutputBitDepth,
        EFX_FWActive, EFX_FW4, EFX_FW5, (int)EFX_FW2.z);

    // CA resolution: the fringe applies ONLY while Override Chromatic
    // Aberration is enabled (when it is off the framework applies its CA
    // full-screen and the local fringe must stay zeroed to avoid double-
    // application), so the plumbing below folds into that gate - no CA
    // control-texel fetches ever run while the override is off.
    const int   caMode      = EFX_VL_OverrideCA ? EFX_VL_CA : 0;
    const float caStrength  = EFX_VL_OverrideCA ? EFX_VL_CAStrength : 0.0;
    const float caSpread    = max(EFX_VL_CASpread, 0.0);
    // Per-light CA Visibility controls weight each light's contribution
    // to the local fringe. The effect enable and any-light-enabled state
    // remain the master activity gates.
    // Inactive-effect bypass (single-exit form): with no light enabled the
    // composite of the source with itself at region 0 is exactly the source
    // (bit-identical; with a non-Normal framework blend mode the full
    // EFX_Blend - including the expensive W3C non-separable modes - would
    // otherwise be evaluated and discarded), so the kernel body below is
    // skipped through an explicit [branch] on the hoisted flag: the depth
    // fetch, the region gate, the per-light marches, the shaft estimation
    // and the CA fringe all fold out, and compositeDepth keeps its neutral
    // 1.0 publish. The bypass shares the full path's one Debanding &
    // Dithering stage and one debug compositor: the hoisted presence is
    // zero, so the scoped stage is a no-op on normal output (a local DD
    // override must never process a zero-contribution frame), while the
    // shared previews (10-12) render on the untouched source through the
    // same stage - the stage's override-off ddPreview term reproduces the
    // removed exit's override-off preview exactly. The effect-specific
    // diagnostics (6-9) keep their truthful black readout below; the
    // unusable-depth and out-of-region exits live inside the body and keep
    // their own early returns (they publish compositeDepth and the magenta
    // depth diagnostic exactly as before).
    const bool bypass = !effectActive;
    float4 raw = src;
    float4 finalColor = src;
    float region = 0.0;
    float lightPresence = 0.0;
    [branch] if (bypass && debugMode >= 6 && debugMode <= 9)
    {
        compositeOut = float4(0.0.xxx, 1.0);
        return;
    }
    [branch] if (!bypass)
    {
        const float depth = EFX_SampleDepth(uv);
        compositeDepth = depth;
        // Unusable-depth early-out (the shared suite convention): with a
        // degenerate/constant depth plane the occlusion march's binary test
        // collapses (lights would flicker or vanish) while the full march cost is
        // still paid - so the frame passes through untouched with the magenta
        // depth diagnostic and the effect-specific views report their truthful
        // zero signal.
        if (!depthState.usable)
        {
            if (debugMode >= 6 && debugMode <= 9)
            {
                compositeOut = float4(0.0.xxx, 1.0);
                return;
            }
            compositeOut = EFX_DebugOutputCached(src, src, src, debugMode, float3(1.0, 0.0, 1.0), uv, EFX_FWActive,
                                   depthState.layer, depthState.nearBound, depthState.farBound,
                                   depthState.cull, depthState.usable, fw9);
            return;
        }

        // Resolve the active depth region before per-light work. Reuse this factor
        // in the final composite so pixels outside the selected range do not run
        // ray marching, adaptive sampling, color gathers or local post-processing.
        // Diagnostic views remain full-screen for inspection.
        region = EFX_Kernel_DepthGateD(depth, depthState, 1.0);
        if (!(region > 0.0) && debugMode < 2)
        {
            compositeOut = EFX_DebugOutputCached(src, src, src, debugMode, 0.0.xxx, uv, EFX_FWActive,
                                           depthState.layer, depthState.nearBound, depthState.farBound,
                                           depthState.cull, depthState.usable, fw9);
            return;
        }

        // The ray/step contract: the local override routes the implementation's
        // own uniforms; otherwise the framework's shared Ray Tracing values apply
        // and the framework's global Enable Ray Tracing master switch governs the
        // estimator's enable state (the override IS the enable when on).
        const bool frameworkRayTracing = EFX_FWActive && !EFX_VL_OverrideRT;
        const bool frameworkFov = EFX_FWActive && EFX_VL_FOVSource == 0;
        float4 EFX_FW7RT = (frameworkRayTracing || frameworkFov)
            ? EFX_Kernel_Texel(7) : 0.0.xxxx;
        float4 EFX_FW8RT = frameworkRayTracing ? EFX_Kernel_Texel(8) : 0.0.xxxx;
        const EFX_RTGlobalState rtState = EFX_Kernel_RTState(EFX_VL_OverrideRT, EFX_FWActive, EFX_FW7RT, EFX_FW8RT,
                                                             EFX_VL_RTRayLength,
                                                             EFX_VL_RTJitterPattern);
        // Adaptive Sampling resolution (the shared override contract): texel
        // 6.y carries the framework's global Adaptive Sampling master switch,
        // texel 6.z the global policy. Without the local override a framework
        // switch that is off resolves the policy to Fixed Quality (0); with the
        // override the local combo index maps onto the shared policy codes.
        float4 EFX_FW6AS = (!EFX_VL_OverrideAS && EFX_FWActive)
            ? EFX_Kernel_Texel(6) : 0.0.xxxx;
        // Texel 9 is shared with the screenshot guard above. Load it here only
        // when the global Frame-Time Guard / Hybrid policy consumes its budget
        // floor and no diagnostic path has already fetched it.
        const bool needsFrameworkAdaptiveBudget = !EFX_VL_OverrideAS
            && EFX_FWActive && EFX_FW6AS.y > 0.5 && EFX_FW6AS.z >= 2.0;
        if (needsFrameworkAdaptiveBudget && !screenshotStateNeeded)
            fw9 = EFX_Kernel_Texel(9);
        const float4 EFX_FW9AS = needsFrameworkAdaptiveBudget ? fw9 : 0.0.xxxx;
        const EFX_AdaptiveSamplingState adaptiveState = EFX_Kernel_AdaptiveSamplingState(EFX_VL_OverrideAS, EFX_VL_SamplingPolicy, EFX_VL_TargetFrameTimeMs, EFX_VL_MinimumBudgetRatio, 0.0, EFX_FWActive, EFX_FW6AS, EFX_FW9AS);
        const int samplingPolicyResolved = adaptiveState.policy;

        float tanV, tanH;
        EFX_VL_CameraTangentPair(EFX_FWActive, EFX_FW7RT.z, tanV, tanH);
        const float3 viewPos = EFX_RT_ViewPos(uv, depth, tanV, tanH);

        const float sceneLuma = max(EFX_Luma(src.rgb), 0.0);
        // The per-light scene responses resolve inside each light's own
        // evaluation (THIS light's Brightness Threshold / Luminance Response /
        // Ambient Response / Anisotropy through the shared EFX_VCore_ cores -
        // zero-cost at their neutral settings).

        // The shared ambient environment estimate for the per-light atmospheric

        // fetched ONCE per pixel through the shared EFX_VCore_AmbientColor ring
        // (the documented fixed-radius 9-tap pixel-isotropic ring at 0.3 x frame
        // height) while ANY light's Ambient Color Response is above 0
        // (uniform-coherent - the three per-light blends ride the same
        // environment chroma), skipped entirely otherwise (the ring's 8 marginal
        // fetches never execute).
        const bool anyAmbientColor = (EFX_VL_Light1Enable && EFX_VL_Light1AmbientColorResponse > 0.0)
                                  || (EFX_VL_Light2Enable && EFX_VL_Light2AmbientColorResponse > 0.0)
                                  || (EFX_VL_Light3Enable && EFX_VL_Light3AmbientColorResponse > 0.0);
        float3 envChroma = 0.0.xxx;
        float envLuma = 0.0;
        if (anyAmbientColor)
        {
            const float3 env = EFX_VCore_AmbientColor(uv, src.rgb, 0.3 * (float)BUFFER_HEIGHT);
            envLuma = EFX_Luma(env);
            envChroma = env * rcp(max(envLuma, EFX_EPSILON));
        }

        // The march budget uses the shared adaptive-sampling policy. Its local
        // depth-edge complexity reuses the one-pixel cache when a light uses the
        // same zero-spread footprint; wider per-light radii remain independent.
        const int baseSteps = (quality <= 0) ? 4 : ((quality == 1) ? 6 : ((quality == 2) ? 8 : 12));
        const bool policyUsesComplexity = (samplingPolicyResolved == 1 || samplingPolicyResolved == 3);
        // Adaptive complexity uses the shared axial one-pixel edge evidence.
        // Zero-spread highlights consume the same cache; wider per-light radii
        // fetch their own samples inside the evaluator.
        const bool anyZeroSpreadHighlights =
            (EFX_VL_Light1Enable && ((EFX_VL_Light1Highlights > 0.0 || EFX_VL_Light1HighlightBloom > 0.0)
                && EFX_VL_Light1HighlightSpread <= 0.0))
            || (EFX_VL_Light2Enable && ((EFX_VL_Light2Highlights > 0.0 || EFX_VL_Light2HighlightBloom > 0.0)
                && EFX_VL_Light2HighlightSpread <= 0.0))
            || (EFX_VL_Light3Enable && ((EFX_VL_Light3Highlights > 0.0 || EFX_VL_Light3HighlightBloom > 0.0)
                && EFX_VL_Light3HighlightSpread <= 0.0));
        const int highlightCacheQuality = anyZeroSpreadHighlights ? quality : 0;
        EFX_Highlight_EdgeCache highlightEdgeCache;
        highlightEdgeCache.axialDepths = 0.0.xxxx;
        highlightEdgeCache.diagonalDepths = 0.0.xxxx;
        highlightEdgeCache.quality = -1;
        if (depthState.usable && (policyUsesComplexity || anyZeroSpreadHighlights))
            highlightEdgeCache = EFX_Highlight_LoadEdgeCache(uv, highlightCacheQuality);

        float edgeComplexity = 1.0;
        if (policyUsesComplexity && depthState.usable)
            edgeComplexity = saturate(EFX_Highlight_EdgeMagnitude(
                uv, depth, 0.0, 0, highlightEdgeCache.axialDepths,
                highlightEdgeCache.diagonalDepths, highlightEdgeCache.quality) * 12.0);
        // The frame-time guard's budget resolution: while Override Adaptive
        // Sampling is off, the FRAMEWORK's own global target and floor (its
        // Adaptive Sampling group: texel 6.w and texel 9.y) drive the guard -
        // the local sliders are inert exactly as their tooltips document. With
        // the framework inactive the shipped local defaults keep rendering
        // identical.
        // Texel 9's budget channel (.y) is consumed only in the framework-global
        // adaptive path: the local override routes to this effect's own slider,
        // and the fixed policy (0) exits EFX_AdaptiveSampleCount before reading
        // the budget - so the fetch folds into the exact consuming condition
        // (bit-identical; the default configuration saves one control fetch per
        // pixel). Where the live sets overlap with the screenshot guard above,
        // the fw9 hoist is reused instead of re-fetching the same texel.
        const float asTargetMs   = adaptiveState.targetFrameTimeMs;
        const float asMinRatio   = adaptiveState.minimumBudgetRatio;
        const int marchSteps = EFX_AdaptiveSampleCount(baseSteps, 3, samplingPolicyResolved,
                                                       edgeComplexity,
                                                       EFX_VL_FrameTime, asTargetMs, asMinRatio);
        // The jitter phase: 0 keeps the frame-stable deterministic probes
        // (bit-identical to the default march); the temporal phase comes from
        // the shared jitter source.
        const float jitterPhase = rtState.temporalJitter
            ? EFX_RT_JitterEx(pos.xy, rtState.temporalJitter, rtState.jitterPattern)
            : 0.0;
        // Fetch the small per-light camera offsets only while an enabled,
        // contributing light has a nonzero movement response. All four positioning
        // spaces consume these offsets; zero-response lights skip the history reads.
        const bool anyCameraOffset = EFX_VL_Enable
            && ((EFX_VL_Light1Enable && (EFX_VL_Light1Intensity > 0.0 || (EFX_VL_Light1ShaftsIntensity > 0.0 && EFX_VL_Light1ShaftsTrackingStrength > 0.0 && EFX_VL_Light1ShaftsSourceMode == 0) || EFX_VL_Light1Highlights > 0.0 || EFX_VL_Light1HighlightBloom > 0.0) && EFX_VL_Light1CameraResponse > 0.0)
                || (EFX_VL_Light2Enable && (EFX_VL_Light2Intensity > 0.0 || (EFX_VL_Light2ShaftsIntensity > 0.0 && EFX_VL_Light2ShaftsTrackingStrength > 0.0 && EFX_VL_Light2ShaftsSourceMode == 0) || EFX_VL_Light2Highlights > 0.0 || EFX_VL_Light2HighlightBloom > 0.0) && EFX_VL_Light2CameraResponse > 0.0)
                || (EFX_VL_Light3Enable && (EFX_VL_Light3Intensity > 0.0 || (EFX_VL_Light3ShaftsIntensity > 0.0 && EFX_VL_Light3ShaftsTrackingStrength > 0.0 && EFX_VL_Light3ShaftsSourceMode == 0) || EFX_VL_Light3Highlights > 0.0 || EFX_VL_Light3HighlightBloom > 0.0) && EFX_VL_Light3CameraResponse > 0.0));
        float2 anchor1 = 0.0.xx, anchor2 = 0.0.xx, anchor3 = 0.0.xx;
        if (anyCameraOffset)
        {
            anchor1 = tex2Dlod(EFX_VL_AnchorSampler, float4(1.0 / 6.0, 0.5, 0.0, 0.0)).xy;
            anchor2 = tex2Dlod(EFX_VL_AnchorSampler, float4(3.0 / 6.0, 0.5, 0.0, 0.0)).xy;
            anchor3 = tex2Dlod(EFX_VL_AnchorSampler, float4(5.0 / 6.0, 0.5, 0.0, 0.0)).xy;
        }

        const float timeSeconds = EFX_VL_Timer * 0.001;

        // The per-light emission colors, resolved through the centralized Color
        // Preset table (EchelonFX_SceneColor.fxh) exactly like the Volumetric
        // Fog / Dust media palettes: each light's own tailored Natural (the same
        // value its Color control defaults to, so the default rendering is
        // bit-identical), the pixel's LOCAL light chromaticity for Chroma (no
        // neighborhood fetch, so a bright source elsewhere cannot ghost into a
        // light's glow), the two hybrid modes derived from source and the selected
        // Color control, the pixel's source color for Source, and the light's own
        // Color for Custom. The Color Adaptation path keeps the shared 8-tap
        // ring, fetched only while any light carries an adaptation above 0.
        const bool anyPresetChroma = (EFX_VL_Light1ColorPreset == EFX_PRESET_CHROMA)
                                  || (EFX_VL_Light2ColorPreset == EFX_PRESET_CHROMA)
                                  || (EFX_VL_Light3ColorPreset == EFX_PRESET_CHROMA);
        const bool anyAdaptation = (EFX_VL_Light1Enable && EFX_VL_Light1ColorAdaptation > 0.0)
                                || (EFX_VL_Light2Enable && EFX_VL_Light2ColorAdaptation > 0.0)
                                || (EFX_VL_Light3Enable && EFX_VL_Light3ColorAdaptation > 0.0);
        const float3 lightLocalChroma = anyPresetChroma ? EFX_VCore_LocalChroma(src.rgb) : 1.0.xxx;
        const float3 lightEnvChroma = anyAdaptation ? EFX_VCore_DominantChroma(uv, src.rgb) : 1.0.xxx;
        const float3 light1Color = EFX_ResolveColorPreset(EFX_VL_Light1ColorPreset, float3(1.0, 0.85, 0.6),
                                                          EFX_VL_Light1Color, src.rgb, lightLocalChroma);
        const float3 light2Color = EFX_ResolveColorPreset(EFX_VL_Light2ColorPreset, float3(0.6, 0.8, 1.0),
                                                          EFX_VL_Light2Color, src.rgb, lightLocalChroma);
        const float3 light3Color = EFX_ResolveColorPreset(EFX_VL_Light3ColorPreset, float3(1.0, 0.6, 0.8),
                                                          EFX_VL_Light3Color, src.rgb, lightLocalChroma);

        // Reconstruct only radial source gathers; all receiver-sensitive work below
        // continues to run on the original full-resolution grid.
        const int shaftResolution = EFX_Kernel_Resolution(
            EFX_VL_Resolution, EFX_FWActive,
            (int)((EFX_FWActive && EFX_VL_Resolution == EFX_KERNEL_RESOLUTION_GLOBAL)
                ? EFX_Kernel_Texel(8).y : 0.0));
        const bool requestCoarseShafts = debugMode == 0 && blendMode == EFX_KERNEL_BLEND_MODE
            && (shaftResolution == EFX_KERNEL_RESOLUTION_HALF
                || shaftResolution == EFX_KERNEL_RESOLUTION_QUARTER);
        float3 coarseShaftSource1 = 0.0.xxx;
        float3 coarseShaftSource2 = 0.0.xxx;
        float3 coarseShaftSource3 = 0.0.xxx;
        bool coarseShaft1Valid = false;
        bool coarseShaft2Valid = false;
        bool coarseShaft3Valid = false;
        if (requestCoarseShafts)
        {
            float4 reconstructed1, reconstructed2, reconstructed3;
            if (shaftResolution == EFX_KERNEL_RESOLUTION_HALF)
            {
                const float2 coarseTexel = rcp(float2((BUFFER_WIDTH + 1) / 2, (BUFFER_HEIGHT + 1) / 2));
                reconstructed1 = EFX_BilateralUpsampleRGBA(uv, depth, EFX_VL_HalfLight1SourcePoint, EFX_VL_HalfDepthGuidePoint, coarseTexel, 0.02);
                reconstructed2 = EFX_BilateralUpsampleRGBA(uv, depth, EFX_VL_HalfLight2SourcePoint, EFX_VL_HalfDepthGuidePoint, coarseTexel, 0.02);
                reconstructed3 = EFX_BilateralUpsampleRGBA(uv, depth, EFX_VL_HalfLight3SourcePoint, EFX_VL_HalfDepthGuidePoint, coarseTexel, 0.02);
            }
            else
            {
                const float2 coarseTexel = rcp(float2((BUFFER_WIDTH + 3) / 4, (BUFFER_HEIGHT + 3) / 4));
                reconstructed1 = EFX_BilateralUpsampleRGBA(uv, depth, EFX_VL_QuarterLight1SourcePoint, EFX_VL_QuarterDepthGuidePoint, coarseTexel, 0.02);
                reconstructed2 = EFX_BilateralUpsampleRGBA(uv, depth, EFX_VL_QuarterLight2SourcePoint, EFX_VL_QuarterDepthGuidePoint, coarseTexel, 0.02);
                reconstructed3 = EFX_BilateralUpsampleRGBA(uv, depth, EFX_VL_QuarterLight3SourcePoint, EFX_VL_QuarterDepthGuidePoint, coarseTexel, 0.02);
            }
            // Per-light validity: one light's disocclusion sentinel (a negative
            // alpha from the bilateral upsample) must not force the full-res
            // shaft gather for the other lights whose coarse footprints are
            // valid.
            coarseShaft1Valid = reconstructed1.a >= 0.0;
            coarseShaft2Valid = reconstructed2.a >= 0.0;
            coarseShaft3Valid = reconstructed3.a >= 0.0;
            if (coarseShaft1Valid)
                coarseShaftSource1 = reconstructed1.rgb;
            if (coarseShaft2Valid)
                coarseShaftSource2 = reconstructed2.rgb;
            if (coarseShaft3Valid)
                coarseShaftSource3 = reconstructed3.rgb;
        }

        // The three lights: one identical implementation, three parameter sets.
        // Each light consumes its own scene-response controls (Brightness
        // Threshold / Luminance Response / Ambient Response / Scattering
        // Intensity / Anisotropy / Depth Perception) and its own atmospheric
        // coloring controls (Color Scattering / Ambient Color Response /
        // Saturation) - the shared environment estimate rides in once.
        // Keep the three configured lights behind one rolled helper call site.
        // HLSL functions inline by default; the fixed draw-uniform loop prevents
        // FXC from cloning the full animation, lighting, highlight and occlusion
        // helper tree three times. Each iteration selects the original parameter
        // set in Light 1 -> Light 3 order.
        float3 lightFieldAccum = 0.0.xxx;
        float totalPresenceAccum = 0.0;
        float light1Presence = 0.0;
        float light2Presence = 0.0;
        float light3Presence = 0.0;
        float debugOcclusion = 1.0;
        bool debugOcclusionSelected = false;
        [loop]
        for (int lightIndex = 0; lightIndex < 3; ++lightIndex)
        {
            const bool selectedEnable = (lightIndex == 0) ? EFX_VL_Light1Enable
                                      : (lightIndex == 1) ? EFX_VL_Light2Enable
                                                          : EFX_VL_Light3Enable;
            const float selectedIntensity = (lightIndex == 0) ? EFX_VL_Light1Intensity
                                           : (lightIndex == 1) ? EFX_VL_Light2Intensity
                                                               : EFX_VL_Light3Intensity;
            const float selectedShaftIntensity = (lightIndex == 0) ? EFX_VL_Light1ShaftsIntensity
                                                  : (lightIndex == 1) ? EFX_VL_Light2ShaftsIntensity
                                                                      : EFX_VL_Light3ShaftsIntensity;
            const float selectedHighlights = (lightIndex == 0)
                ? max(EFX_VL_Light1Highlights, EFX_VL_Light1HighlightBloom)
                : (lightIndex == 1)
                    ? max(EFX_VL_Light2Highlights, EFX_VL_Light2HighlightBloom)
                    : max(EFX_VL_Light3Highlights, EFX_VL_Light3HighlightBloom);
            float3 evaluatedField = 0.0.xxx;
            float evaluatedPresence = 0.0;
            float evaluatedVisibility = 1.0;
            float3 evaluatedGlow = 0.0.xxx;
            const float3 selectedCoarseShaftSource = lightIndex == 0
                ? coarseShaftSource1 : (lightIndex == 1 ? coarseShaftSource2 : coarseShaftSource3);
            const bool selectedCoarseShaftValid = lightIndex == 0
                ? coarseShaft1Valid : (lightIndex == 1 ? coarseShaft2Valid : coarseShaft3Valid);
            EFX_VL_EvaluateLight(
                lightIndex, selectedEnable,
                clamp((lightIndex == 0 ? EFX_VL_Light1Space
                    : (lightIndex == 1 ? EFX_VL_Light2Space : EFX_VL_Light3Space)), 0, 3),
                (lightIndex == 0 ? EFX_VL_Light1Position : (lightIndex == 1 ? EFX_VL_Light2Position : EFX_VL_Light3Position)),
                (lightIndex == 0 ? anchor1 : (lightIndex == 1 ? anchor2 : anchor3)),
                (lightIndex == 0 ? light1Color : (lightIndex == 1 ? light2Color : light3Color)),
                selectedIntensity,
                (lightIndex == 0 ? EFX_VL_Light1Size : (lightIndex == 1 ? EFX_VL_Light2Size : EFX_VL_Light3Size)),
                (lightIndex == 0 ? EFX_VL_Light1Bloom : (lightIndex == 1 ? EFX_VL_Light2Bloom : EFX_VL_Light3Bloom)),
                (lightIndex == 0 ? EFX_VL_Light1Scale : (lightIndex == 1 ? EFX_VL_Light2Scale : EFX_VL_Light3Scale)),
                selectedCoarseShaftSource, selectedCoarseShaftValid,
                (lightIndex == 0 ? EFX_VL_Light1Softness : (lightIndex == 1 ? EFX_VL_Light2Softness : EFX_VL_Light3Softness)),
                (lightIndex == 0 ? EFX_VL_Light1Luminescence : (lightIndex == 1 ? EFX_VL_Light2Luminescence : EFX_VL_Light3Luminescence)),
                (lightIndex == 0 ? EFX_VL_Light1Attenuation : (lightIndex == 1 ? EFX_VL_Light2Attenuation : EFX_VL_Light3Attenuation)),
                (lightIndex == 0 ? EFX_VL_Light1BrightnessThreshold : (lightIndex == 1 ? EFX_VL_Light2BrightnessThreshold : EFX_VL_Light3BrightnessThreshold)),
                (lightIndex == 0 ? EFX_VL_Light1LightingContrast : (lightIndex == 1 ? EFX_VL_Light2LightingContrast : EFX_VL_Light3LightingContrast)),
                (lightIndex == 0 ? EFX_VL_Light1LightingCurve : (lightIndex == 1 ? EFX_VL_Light2LightingCurve : EFX_VL_Light3LightingCurve)),
                (lightIndex == 0 ? EFX_VL_Light1ContrastPivotOffset : (lightIndex == 1 ? EFX_VL_Light2ContrastPivotOffset : EFX_VL_Light3ContrastPivotOffset)),
                (lightIndex == 0 ? EFX_VL_Light1LuminanceResponse : (lightIndex == 1 ? EFX_VL_Light2LuminanceResponse : EFX_VL_Light3LuminanceResponse)),
                (lightIndex == 0 ? EFX_VL_Light1AmbientResponse : (lightIndex == 1 ? EFX_VL_Light2AmbientResponse : EFX_VL_Light3AmbientResponse)),
                (lightIndex == 0 ? EFX_VL_Light1Scattering : (lightIndex == 1 ? EFX_VL_Light2Scattering : EFX_VL_Light3Scattering)),
                (lightIndex == 0 ? EFX_VL_Light1Glow : (lightIndex == 1 ? EFX_VL_Light2Glow : EFX_VL_Light3Glow)),
                (lightIndex == 0 ? EFX_VL_Light1Anisotropy : (lightIndex == 1 ? EFX_VL_Light2Anisotropy : EFX_VL_Light3Anisotropy)),
                (lightIndex == 0 ? EFX_VL_Light1DepthPerception : (lightIndex == 1 ? EFX_VL_Light2DepthPerception : EFX_VL_Light3DepthPerception)),
                (lightIndex == 0 ? EFX_VL_Light1Highlights : (lightIndex == 1 ? EFX_VL_Light2Highlights : EFX_VL_Light3Highlights)),
                (lightIndex == 0 ? EFX_VL_Light1HighlightThreshold : (lightIndex == 1 ? EFX_VL_Light2HighlightThreshold : EFX_VL_Light3HighlightThreshold)),
                (lightIndex == 0 ? EFX_VL_Light1HighlightSpread : (lightIndex == 1 ? EFX_VL_Light2HighlightSpread : EFX_VL_Light3HighlightSpread)),
                (lightIndex == 0 ? EFX_VL_Light1HighlightScattering : (lightIndex == 1 ? EFX_VL_Light2HighlightScattering : EFX_VL_Light3HighlightScattering)),
                (lightIndex == 0 ? EFX_VL_Light1HighlightThickness : (lightIndex == 1 ? EFX_VL_Light2HighlightThickness : EFX_VL_Light3HighlightThickness)),
                (lightIndex == 0 ? EFX_VL_Light1HighlightOcclusion : (lightIndex == 1 ? EFX_VL_Light2HighlightOcclusion : EFX_VL_Light3HighlightOcclusion)),
                (lightIndex == 0 ? EFX_VL_Light1HighlightGloss : (lightIndex == 1 ? EFX_VL_Light2HighlightGloss : EFX_VL_Light3HighlightGloss)),
                (lightIndex == 0 ? EFX_VL_Light1HighlightBloom : (lightIndex == 1 ? EFX_VL_Light2HighlightBloom : EFX_VL_Light3HighlightBloom)),
                (lightIndex == 0 ? EFX_VL_Light1HighlightBlur : (lightIndex == 1 ? EFX_VL_Light2HighlightBlur : EFX_VL_Light3HighlightBlur)),
                (lightIndex == 0 ? EFX_VL_Light1HighlightDepthBias : (lightIndex == 1 ? EFX_VL_Light2HighlightDepthBias : EFX_VL_Light3HighlightDepthBias)),
                (lightIndex == 0 ? EFX_VL_Light1HighlightFalloff : (lightIndex == 1 ? EFX_VL_Light2HighlightFalloff : EFX_VL_Light3HighlightFalloff)),
                (lightIndex == 0 ? EFX_VL_Light1HighlightDepthSensitivity : (lightIndex == 1 ? EFX_VL_Light2HighlightDepthSensitivity : EFX_VL_Light3HighlightDepthSensitivity)),
                (lightIndex == 0 ? EFX_VL_Light1HighlightSurfaceResponse : (lightIndex == 1 ? EFX_VL_Light2HighlightSurfaceResponse : EFX_VL_Light3HighlightSurfaceResponse)),
                highlightEdgeCache,
                (lightIndex == 0 ? EFX_VL_Light1ShaftsIntensity : (lightIndex == 1 ? EFX_VL_Light2ShaftsIntensity : EFX_VL_Light3ShaftsIntensity)),
                (lightIndex == 0 ? EFX_VL_Light1ShaftsReach : (lightIndex == 1 ? EFX_VL_Light2ShaftsReach : EFX_VL_Light3ShaftsReach)),
                (lightIndex == 0 ? EFX_VL_Light1ShaftsCurve : (lightIndex == 1 ? EFX_VL_Light2ShaftsCurve : EFX_VL_Light3ShaftsCurve)),
                (lightIndex == 0 ? EFX_VL_Light1ShaftsAnisotropy : (lightIndex == 1 ? EFX_VL_Light2ShaftsAnisotropy : EFX_VL_Light3ShaftsAnisotropy)),
                (lightIndex == 0 ? EFX_VL_Light1ShaftsBrightPass : (lightIndex == 1 ? EFX_VL_Light2ShaftsBrightPass : EFX_VL_Light3ShaftsBrightPass)),
                (lightIndex == 0 ? EFX_VL_Light1ShaftsThreshold : (lightIndex == 1 ? EFX_VL_Light2ShaftsThreshold : EFX_VL_Light3ShaftsThreshold)),
                (lightIndex == 0 ? EFX_VL_Light1ShaftsSoftKnee : (lightIndex == 1 ? EFX_VL_Light2ShaftsSoftKnee : EFX_VL_Light3ShaftsSoftKnee)),
                (lightIndex == 0 ? EFX_VL_Light1ShaftsNearDepthFloor : (lightIndex == 1 ? EFX_VL_Light2ShaftsNearDepthFloor : EFX_VL_Light3ShaftsNearDepthFloor)),
                (lightIndex == 0 ? EFX_VL_Light1ShaftsExtinction : (lightIndex == 1 ? EFX_VL_Light2ShaftsExtinction : EFX_VL_Light3ShaftsExtinction)),
                (lightIndex == 0 ? EFX_VL_Light1AnimMode : (lightIndex == 1 ? EFX_VL_Light2AnimMode : EFX_VL_Light3AnimMode)),
                (lightIndex == 0 ? EFX_VL_Light1AnimSpeed : (lightIndex == 1 ? EFX_VL_Light2AnimSpeed : EFX_VL_Light3AnimSpeed)),
                (lightIndex == 0 ? EFX_VL_Light1AnimStrength : (lightIndex == 1 ? EFX_VL_Light2AnimStrength : EFX_VL_Light3AnimStrength)),
                depthState.usable,
                uv,
                viewPos,
                depth,
                tanV,
                tanH,
                quality, EFX_FWActive, EFX_FW7RT.z,
                EFX_VL_FOVSource, EFX_VL_FieldOfView, EFX_VL_FieldOfViewAxis,
                rtState.enabled ? EFX_VL_RTImplementation : 0,
                marchSteps,
                // The shared ray length applies only while the Framework RT master
                // (or the local override) enables ray tracing; otherwise the
                // evaluator falls back to its unit-length binary march on
                // shaft/highlight pixels only.
                rtState.enabled ? rtState.rayLength : 0.0,
                EFX_VL_RTStepLength,
                jitterPhase,
                EFX_VL_RTOcclusionBias,
                EFX_VL_RTOcclusionDensity,
                EFX_VL_AtmosphericPerspective,
                sceneLuma,
                timeSeconds,
                (lightIndex == 0 ? EFX_VL_Light1Turbulence : (lightIndex == 1 ? EFX_VL_Light2Turbulence : EFX_VL_Light3Turbulence)),
                (lightIndex == 0 ? EFX_VL_Light1Gusts : (lightIndex == 1 ? EFX_VL_Light2Gusts : EFX_VL_Light3Gusts)),
                (float)(lightIndex + 1),
                (lightIndex == 0 ? EFX_VL_Light1ColorAdaptation : (lightIndex == 1 ? EFX_VL_Light2ColorAdaptation : EFX_VL_Light3ColorAdaptation)),
                (lightIndex == 0 ? EFX_VL_Light1ColorScattering : (lightIndex == 1 ? EFX_VL_Light2ColorScattering : EFX_VL_Light3ColorScattering)),
                (lightIndex == 0 ? EFX_VL_Light1AmbientColorResponse : (lightIndex == 1 ? EFX_VL_Light2AmbientColorResponse : EFX_VL_Light3AmbientColorResponse)),
                (lightIndex == 0 ? EFX_VL_Light1AtmosphericTint : (lightIndex == 1 ? EFX_VL_Light2AtmosphericTint : EFX_VL_Light3AtmosphericTint)),
                (lightIndex == 0 ? EFX_VL_Light1Saturation : (lightIndex == 1 ? EFX_VL_Light2Saturation : EFX_VL_Light3Saturation)),
                (lightIndex == 0 ? EFX_VL_Light1SurfaceResponse : (lightIndex == 1 ? EFX_VL_Light2SurfaceResponse : EFX_VL_Light3SurfaceResponse)),
                src.rgb,
                lightEnvChroma,
                envChroma,
                envLuma,
                anyAmbientColor,
                debugMode == 9,
                evaluatedField, evaluatedPresence, evaluatedVisibility, evaluatedGlow
            );
            lightFieldAccum += evaluatedField;
            totalPresenceAccum += evaluatedPresence;
            if (lightIndex == 0)
            {
                light1Presence = evaluatedPresence;
            }
            else if (lightIndex == 1)
            {
                light2Presence = evaluatedPresence;
            }
            else
            {
                light3Presence = evaluatedPresence;
            }
            if (!debugOcclusionSelected && selectedEnable
                && (selectedIntensity > 0.0 || selectedShaftIntensity > 0.0
                    || selectedHighlights > 0.0))
            {
                debugOcclusion = evaluatedVisibility;
                debugOcclusionSelected = true;
            }
        }
        // The evaluate helper folds its volumetric glow into the field before
        // returning, so the accumulated fields are the complete light field.
        float3 lightField = lightFieldAccum;
        float totalPresence = saturate(totalPresenceAccum);

        // Scene luminance adaptation (the shared EFX_VCore_SceneLumaAdapt core,
        // the same contract both Volumetric Fog and Dust elements consume): dark
        // scenes carry dimmer virtual lights, bright scenes brighter - the lights
        // quiet in the dark instead of glowing artificially. Applied once to the
        // accumulated field (and its composite weight) after every per-light
        // response and per-light atmospheric coloring (the per-light responses
        // and the Fog/Dust color chain resolve inside EFX_VL_EvaluateLight above,
        // so the adaptation is the last stage the accumulated field passes
        // through). 0 (the default) resolves the neutral 1.0 factor,
        // bit-identical. The tone-mapped luminance uses the pixel's own scene
        // light, exactly like the Fog/Dust consumers.
        const float sceneLumaAdapt = EFX_VCore_SceneLumaAdapt(EFX_VCore_ToneMappedLuma(sceneLuma),
                                                              EFX_VL_SceneLuminanceAdaptation);
        lightField *= sceneLumaAdapt;
        totalPresence = saturate(totalPresence * sceneLumaAdapt);
        // Each light applies its own shaft-highlight response and atmospheric
        // color before the light fields are accumulated. Shared response helpers
        // keep those controls local to the contributing light.
        float3 fringeDelta = 0.0.xxx;
        // When OverrideCA is OFF, this effect applies NO CA itself (the Framework
        // applies CA full-screen, so the local fringe must be zeroed to avoid
        // double-application). When OverrideCA is ON, the CA pipeline is the
        // Suite's two-tier per-feature CA Visibility architecture:
        //   Tier 1 - the GLOBAL CA: the centralized Chromatic Aberration group's
        //     Implementation / CA Strength / CA Spread fringe, applied across
        //     the lights' combined contribution.
        //   Tier 2 - the PER-LIGHT ADDITIVE ENHANCEMENTS: each light's CA
        //     Visibility scales an additive copy of the same centralized fringe,
        //     weighted by that light's own presence.
        //
        // EFX_CompositeMasked multiplies fringeDelta by its resolved region.
        // Normal blending uses the depth region alone, so the delta carries
        // totalPresence. Artistic blending already folds totalPresence into the
        // region; normalize the delta by that same presence so the composite
        // applies the contribution exactly once, not presence-squared.
        if (EFX_VL_OverrideCA && caMode != 0 && caStrength > 0.0 && totalPresence > 0.0)
        {
            const float3 baseFringe = EFX_CA_Fringe(src.rgb, uv, caMode, caStrength, caSpread);
            const float caVisibilityWeight =
                saturate(light1Presence) * saturate(EFX_VL_Light1CAVisibility)
                + saturate(light2Presence) * saturate(EFX_VL_Light2CAVisibility)
                + saturate(light3Presence) * saturate(EFX_VL_Light3CAVisibility);
            const float caScale = (blendMode == 0)
                ? totalPresence + caVisibilityWeight
                : 1.0 + caVisibilityWeight / max(totalPresence, 1e-6);
            fringeDelta = baseFringe * caScale;
        }

        // Lights illuminate independently of the CA gates - the fringe tiers above
        // only scale the chromatic fringe.
        float3 rawRGB = src.rgb + lightField;

        float3 diagnostic = 0.0.xxx;
        if (debugMode == 6) diagnostic = min(1.0, lightField * 4.0);
        else if (debugMode == 7)
        {
            // Show the CA signal after the same region and opacity factors used
            // by EFX_CompositeMasked. This keeps the diagnostic invariant across
            // Normal and artistic blend modes despite their different region
            // presence contracts.
            const float caCompositeRegion = region * ((blendMode == 0) ? 1.0 : totalPresence);
            diagnostic = min(1.0, abs(fringeDelta * caCompositeRegion * saturate(opacity)) * 8.0);
        }
        else if (debugMode == 8)
        {
            // Brightness Gate: the per-light scene-brightness response (each
            // light resolves its own gate from its own Brightness Threshold
            // through the shared EFX_VCore_BrightnessGate core) - the FIRST
            // ENABLED light's gate, the same pick convention the Occlusion view
            // below uses. With no light enabled the first light's gate renders
            // as the neutral diagnostic.
            const float debugGate = EFX_VL_Light1Enable ? EFX_VCore_BrightnessGate(sceneLuma, EFX_VL_Light1BrightnessThreshold)
                                  : EFX_VL_Light2Enable ? EFX_VCore_BrightnessGate(sceneLuma, EFX_VL_Light2BrightnessThreshold)
                                  : EFX_VL_Light3Enable ? EFX_VCore_BrightnessGate(sceneLuma, EFX_VL_Light3BrightnessThreshold)
                                                        : EFX_VCore_BrightnessGate(sceneLuma, EFX_VL_Light1BrightnessThreshold);
            diagnostic = debugGate.xxx;
        }
        else if (debugMode == 9)
        {
            // Occlusion: the first enabled AND LIT light's visibility resolution
            // (1 = fully visible, 0 = fully occluded), matching the Debug View
            // tooltip. A light with Intensity 0 is bypassed before its march (its
            // visibility stays the neutral 1.0), so the pick skips unlit lights
            // instead of showing their constant non-marched value.
            diagnostic = debugOcclusion.xxx;
        }
        if (debugMode >= 6 && debugMode <= 9)
        {
            compositeOut = float4(diagnostic, 1.0);
            return;
        }

        raw = float4(rawRGB, src.a);
        // Light presence drives the per-pixel region mask and must NOT be gated
        // by any CA visibility (the lights illuminate regardless of the CA fringe
        // tiers).
        // The shared compositor scopes artistic blend modes to contributing
        // pixels while keeping user opacity independent of presence. Grain
        // coverage is resolved by the same helper and applied exactly once.
        lightPresence = saturate(totalPresence);
        float effectiveOpacity, effectiveRegion, grainPresence;
        EFX_CompositeScoping(blendMode, opacity, region, lightPresence,
                             effectiveOpacity, effectiveRegion, grainPresence);
        float3 grainDelta = EFX_Kernel_FilmGrainDelta(EFX_VL_OverrideGrain, grainState, pos.xy, raw.rgb, grainPresence, EFX_VL_Timer * 0.001, debugMode);
        finalColor = EFX_CompositeMasked(src, raw, blendMode, effectiveOpacity, effectiveRegion, fringeDelta + grainDelta);
    }

    // Shared Debanding & Dithering stage, single-site form (the Reconstruction
    // family's contract, now suite-wide): one scoped call covers every override
    // state. Override ON blends the local systems only into this effect's active
    // contribution region (the resolved scope; the scoped kernel returns the
    // composite before any sampler work at scope 0). The shared diagnostic views
    // render their on-demand preview at full scope. Override OFF normal output
    // passes through untouched (scope exactly 0) and inherits the Framework's
    // full-screen DebandDither pass, which has already covered the frame exactly
    // once before any EchelonFX effect runs - the global settings are never
    // applied a second time.
    const bool ddPreview = (debugMode >= 10 && debugMode <= 12);
    const float ddScope = EFX_VL_OverrideDD ? saturate(region * lightPresence) : (ddPreview ? 1.0 : 0.0);
    finalColor = EFX_Kernel_DebandDitherScoped(finalColor, uv, pos.xy, ddState, debugMode, 10, ddScope);
    // Override OFF, normal output: inherits the framework's full-screen
    // debanding & dithering application (no per-effect re-application).
    compositeOut = EFX_DebugOutputCached(src, raw, finalColor, debugMode, 0.0.xxx, uv, EFX_FWActive,
                           depthState.layer, depthState.nearBound, depthState.farBound,
                           depthState.cull, depthState.usable, fw9);
    return;
}

// ===========================================================================
// Reservoir receiver-normal sampling and reconstruction
// ===========================================================================

float3 EFX_VL_USRRNormalAt(float2 uv)
{
    const float2 encoded = tex2Dlod(EFX_USRR_NormalCurrentPoint,
                                    float4(EFX_ClampUV(uv), 0.0, 0.0)).rg;
    return EFX_USRR_DecodeNormal(encoded);
}

float2 EFX_VL_USRRNormalFromDepth(float2 uv, float centerDepth, bool frameworkActive)
{
    // The caller supplies the center depth already sampled by the contribution
    // pass. Four neighbor depths reconstruct the receiver normal only when
    // this pixel has a valid lighting contribution and reservoir reuse is on.
    const float4 fw7Fov = (frameworkActive && EFX_VL_FOVSource == 0)
        ? EFX_Kernel_Texel(7) : 0.0.xxxx;
    float tanV, tanH;
    EFX_VL_CameraTangentPair(frameworkActive, fw7Fov.z, tanV, tanH);
    const float2 px = ReShade::PixelSize;
    const float2 uvL = EFX_ClampUV(uv - float2(px.x, 0.0));
    const float2 uvR = EFX_ClampUV(uv + float2(px.x, 0.0));
    const float2 uvU = EFX_ClampUV(uv - float2(0.0, px.y));
    const float2 uvD = EFX_ClampUV(uv + float2(0.0, px.y));

    const float3 centerPos = EFX_RT_ViewPos(uv, centerDepth, tanV, tanH);
    const float3 posL = EFX_RT_ViewPos(uvL, EFX_SampleDepth(uvL), tanV, tanH);
    const float3 posR = EFX_RT_ViewPos(uvR, EFX_SampleDepth(uvR), tanV, tanH);
    const float3 posU = EFX_RT_ViewPos(uvU, EFX_SampleDepth(uvU), tanV, tanH);
    const float3 posD = EFX_RT_ViewPos(uvD, EFX_SampleDepth(uvD), tanV, tanH);
    return EFX_USRR_EncodeNormal(EFX_RT_NormalFromPositions(centerPos, posL, posR, posU, posD));
}

void EFX_VL_ShaftEstimatePS(
    float4 pos : SV_Position, float2 uv : TEXCOORD,
    out float4 guideOut : SV_Target0,
    out float4 light1Out : SV_Target1,
    out float4 light2Out : SV_Target2,
    out float4 light3Out : SV_Target3,
    bool quarterResolution)
{
    const float4 neutralSource = float4(0.0, 0.0, 0.0, 1.0);
    // Establish deterministic MRT values before any early return or branch.
    guideOut = float4(1.0, 0.0, 0.0, 1.0);
    light1Out = neutralSource;
    light2Out = neutralSource;
    light3Out = neutralSource;
    const int selectedResolution = quarterResolution ? EFX_KERNEL_RESOLUTION_QUARTER : EFX_KERNEL_RESOLUTION_HALF;
    if (EFX_VL_ResolvedResolution() != selectedResolution || !EFX_VL_CoarseShaftsAllowed())
    {
        guideOut = float4(1.0, 0.0, 0.0, 1.0);
        light1Out = neutralSource;
        light2Out = neutralSource;
        light3Out = neutralSource;
        return;
    }
    guideOut = quarterResolution ? EFX_VL_BuildDepthGuideQuarter(pos, uv) : EFX_VL_BuildDepthGuideHalf(pos, uv);
    const float2 sampleUV = EFX_ClampUV(uv + guideOut.gb * ReShade::PixelSize);
    const float3 sourceColor = EFX_SampleColor(sampleUV).rgb;
    const float4 fw0 = EFX_Kernel_Texel(0);
    const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_VL_FrameCount);
    const float4 fw2 = EFX_Kernel_Texel(2);
    const float4 fw7Fov = (frameworkActive && EFX_VL_FOVSource == 0)
        ? EFX_Kernel_Texel(7) : 0.0.xxxx;
    const int quality = EFX_Kernel_Quality(EFX_VL_Quality, frameworkActive, (int)fw2.z, EFX_KERNEL_QUALITY);
    float tanV, tanH;
    EFX_VL_CameraTangentPair(frameworkActive, fw7Fov.z, tanV, tanH);
    const float timeSeconds = EFX_VL_Timer * 0.001;
    const bool anyPresetChroma =
        EFX_VL_Light1ColorPreset == EFX_PRESET_CHROMA
        || EFX_VL_Light2ColorPreset == EFX_PRESET_CHROMA
        || EFX_VL_Light3ColorPreset == EFX_PRESET_CHROMA;
    const float3 localChroma = anyPresetChroma ? EFX_VCore_LocalChroma(sourceColor) : 1.0.xxx;
    const bool anyShaftCameraOffset = EFX_VL_Enable
        && ((EFX_VL_Light1Enable && EFX_VL_Light1ShaftsIntensity > 0.0 && EFX_VL_Light1ShaftsTrackingStrength > 0.0 && EFX_VL_Light1ShaftsSourceMode == 0 && EFX_VL_Light1CameraResponse > 0.0)
            || (EFX_VL_Light2Enable && EFX_VL_Light2ShaftsIntensity > 0.0 && EFX_VL_Light2ShaftsTrackingStrength > 0.0 && EFX_VL_Light2ShaftsSourceMode == 0 && EFX_VL_Light2CameraResponse > 0.0)
            || (EFX_VL_Light3Enable && EFX_VL_Light3ShaftsIntensity > 0.0 && EFX_VL_Light3ShaftsTrackingStrength > 0.0 && EFX_VL_Light3ShaftsSourceMode == 0 && EFX_VL_Light3CameraResponse > 0.0));
    float2 anchor1 = 0.0.xx, anchor2 = 0.0.xx, anchor3 = 0.0.xx;
    if (anyShaftCameraOffset)
    {
        anchor1 = tex2Dlod(EFX_VL_AnchorSampler, float4(1.0 / 6.0, 0.5, 0.0, 0.0)).xy;
        anchor2 = tex2Dlod(EFX_VL_AnchorSampler, float4(3.0 / 6.0, 0.5, 0.0, 0.0)).xy;
        anchor3 = tex2Dlod(EFX_VL_AnchorSampler, float4(5.0 / 6.0, 0.5, 0.0, 0.0)).xy;
    }
    light1Out = float4(EFX_VL_SampleShaftSourceForLight(0, sampleUV, sourceColor, localChroma, tanV, tanH, timeSeconds, quality, anchor1, anchor2, anchor3), 1.0);
    light2Out = float4(EFX_VL_SampleShaftSourceForLight(1, sampleUV, sourceColor, localChroma, tanV, tanH, timeSeconds, quality, anchor1, anchor2, anchor3), 1.0);
    light3Out = float4(EFX_VL_SampleShaftSourceForLight(2, sampleUV, sourceColor, localChroma, tanV, tanH, timeSeconds, quality, anchor1, anchor2, anchor3), 1.0);
}

void EFX_VL_ShaftEstimateHalfPS(
    float4 pos : SV_Position, float2 uv : TEXCOORD,
    out float4 guideOut : SV_Target0, out float4 light1Out : SV_Target1,
    out float4 light2Out : SV_Target2, out float4 light3Out : SV_Target3)
{
    // Initialize each MRT at the shader entry point as well as in the shared
    // implementation. FXC's generated wrapper must see a defined value for
    // every target even when the inner uniform gate returns early.
    const float4 neutralSource = float4(0.0, 0.0, 0.0, 1.0);
    guideOut = float4(1.0, 0.0, 0.0, 1.0);
    light1Out = neutralSource;
    light2Out = neutralSource;
    light3Out = neutralSource;
    EFX_VL_ShaftEstimatePS(pos, uv, guideOut, light1Out, light2Out, light3Out, false);
}
void EFX_VL_ShaftEstimateQuarterPS(
    float4 pos : SV_Position, float2 uv : TEXCOORD,
    out float4 guideOut : SV_Target0, out float4 light1Out : SV_Target1,
    out float4 light2Out : SV_Target2, out float4 light3Out : SV_Target3)
{
    // Initialize each MRT at the shader entry point as well as in the shared
    // implementation. FXC's generated wrapper must see a defined value for
    // every target even when the inner uniform gate returns early.
    const float4 neutralSource = float4(0.0, 0.0, 0.0, 1.0);
    guideOut = float4(1.0, 0.0, 0.0, 1.0);
    light1Out = neutralSource;
    light2Out = neutralSource;
    light3Out = neutralSource;
    EFX_VL_ShaftEstimatePS(pos, uv, guideOut, light1Out, light2Out, light3Out, true);
}

void EFX_VL_USRRLayerPS(float4 pos : SV_Position, float2 uv : TEXCOORD,
                          out float4 contributionOut : SV_Target0,
                          out float2 normalOut : SV_Target1)
{
    // The final composite always consumes Current.rgb, even when the
    // Framework control block is absent. Keep building the current-frame
    // contribution from the Kernel's local fallback settings; the alpha
    // channel below only marks it eligible for Framework reservoir reuse.
    const float4 fw0 = EFX_Kernel_Texel(0);
    const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_VL_FrameCount);
    float4 finalEffect;
    float centerDepth;
    float4 source;
    EFX_VL_CompositeBody(pos, uv, finalEffect, centerDepth, source);
    const float3 contribution = finalEffect.rgb - source.rgb;
    const float4 fw2 = EFX_Kernel_Texel(2);
    const int debugMode = EFX_Kernel_Debug(EFX_VL_Debug, frameworkActive, (int)fw2.a);
    // Local CA is part of the region-masked fringe. Reuse would carry that
    // contribution across receiver pixels, so exclude it only while active.
    const bool localCAActive = EFX_VL_OverrideCA && EFX_VL_CA != 0
        && EFX_VL_CAStrength > 0.0;
    const bool localGrainActive = EFX_VL_OverrideGrain
        && EFX_VL_Grain > 0 && EFX_VL_GrainAmount > 0.0;
    const bool localDDActive = EFX_VL_OverrideDD
        && ((EFX_VL_DebandMode > 0 && EFX_VL_DebandStrength > 0.0)
            || (EFX_VL_DitherMode > 0 && EFX_VL_DitherStrength > 0.0));
    const bool localPostProcess = localGrainActive || localDDActive || localCAActive;
    const float valid = (frameworkActive && debugMode == 0 && !localPostProcess
                         && dot(contribution, contribution) > 1.0e-10) ? 1.0 : 0.0;
    contributionOut = float4(contribution, valid);

    // A zero contribution cannot enter the reservoir, so its normal does not
    // need reconstruction. Keep the neutral sentinel for ineligible pixels.
    normalOut = float2(2.0, 2.0);
    if (valid > 0.0 && frameworkActive && centerDepth < 0.99999)
    {
        const float4 settings0 = EFX_Kernel_Texel(13);
        if (settings0.x > 0.5 && (settings0.y > 0.0 || settings0.z > 0.0))
            normalOut = EFX_VL_USRRNormalFromDepth(uv, centerDepth, frameworkActive);
    }
}

void EFX_VL_USRRResolvePS(float4 pos : SV_Position, float2 uv : TEXCOORD,
                          out float4 reservoirState : SV_Target0,
                          out float weightSum : SV_Target1)
{
    const float4 current = tex2Dlod(EFX_USRR_CurrentPoint, float4(EFX_ClampUV(uv), 0.0, 0.0));
    const float4 fw0 = EFX_Kernel_Texel(0);
    const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_VL_FrameCount);
    if (!frameworkActive || current.a <= 0.0)
    {
        reservoirState = float4(current.rgb, 0.0);
        weightSum = 0.0;
        return;
    }
    const float4 settings0 = EFX_Kernel_Texel(13);
    if (settings0.x <= 0.5)
    {
        reservoirState = float4(current.rgb, 0.0);
        weightSum = 0.0;
        return;
    }
    const float4 settings1 = EFX_Kernel_Texel(14);
    if (settings0.y <= 0.0 && settings0.z <= 0.0)
    {
        reservoirState = float4(current.rgb, 1.0);
        weightSum = 1.0;
        return;
    }

    const float centerDepth = EFX_SampleDepth(uv);
    if (centerDepth >= 0.99999)
    {
        reservoirState = float4(current.rgb, 1.0);
        weightSum = 1.0;
        return;
    }
    const float3 centerNormal = EFX_VL_USRRNormalAt(uv);
    const bool anyCameraResponse =
        (EFX_VL_Light1Enable && (EFX_VL_Light1Intensity > 0.0 || (EFX_VL_Light1ShaftsIntensity > 0.0 && EFX_VL_Light1ShaftsTrackingStrength > 0.0 && EFX_VL_Light1ShaftsSourceMode == 0) || EFX_VL_Light1Highlights > 0.0 || EFX_VL_Light1HighlightBloom > 0.0) && EFX_VL_Light1CameraResponse > 0.0)
        || (EFX_VL_Light2Enable && (EFX_VL_Light2Intensity > 0.0 || (EFX_VL_Light2ShaftsIntensity > 0.0 && EFX_VL_Light2ShaftsTrackingStrength > 0.0 && EFX_VL_Light2ShaftsSourceMode == 0) || EFX_VL_Light2Highlights > 0.0 || EFX_VL_Light2HighlightBloom > 0.0) && EFX_VL_Light2CameraResponse > 0.0)
        || (EFX_VL_Light3Enable && (EFX_VL_Light3Intensity > 0.0 || (EFX_VL_Light3ShaftsIntensity > 0.0 && EFX_VL_Light3ShaftsTrackingStrength > 0.0 && EFX_VL_Light3ShaftsSourceMode == 0) || EFX_VL_Light3Highlights > 0.0 || EFX_VL_Light3HighlightBloom > 0.0) && EFX_VL_Light3CameraResponse > 0.0);
    float4 motion = 0.0.xxxx;
    bool motionPublished = false;
    if (settings0.y > 0.0 && anyCameraResponse)
    {
        motionPublished = EFX_Motion_Published(EFX_VL_FrameCount);
        [branch] if (motionPublished)
            motion = EFX_Motion_Sample(uv);
    }
    float4 previousReservoir = 0.0.xxxx;
    float4 previousMeta = 0.0.xxxx;
    float3 previousNormal = 0.0.xxx;
    float2 previousUV;
    if (settings0.y > 0.0 && motionPublished && EFX_Motion_IsValid(motion)
        && EFX_Motion_Confidence(motion) >= settings1.y
        && EFX_Motion_ReprojectionInFrame(uv, motion, previousUV))
    {
        previousReservoir = tex2Dlod(EFX_VL_USRR_HistoryPoint, float4(previousUV, 0.0, 0.0));
        previousMeta = tex2Dlod(EFX_VL_USRR_HistoryMetaPoint, float4(previousUV, 0.0, 0.0));
        previousNormal = EFX_USRR_DecodeNormal(tex2Dlod(
            EFX_VL_USRR_HistoryNormalPoint, float4(previousUV, 0.0, 0.0)).rg);
    }

    float4 leftSample = 0.0.xxxx, rightSample = 0.0.xxxx;
    float4 upSample = 0.0.xxxx, downSample = 0.0.xxxx;
    float leftDepth = 1.0, rightDepth = 1.0, upDepth = 1.0, downDepth = 1.0;
    float3 leftNormal = 0.0.xxx, rightNormal = 0.0.xxx;
    float3 upNormal = 0.0.xxx, downNormal = 0.0.xxx;
    if (settings0.z > 0.0)
    {
        const float2 radiusUV = ReShade::PixelSize * max(settings0.w, 1.0);
        const float2 halfTexel = ReShade::PixelSize * 0.5;
        const float2 leftUV = uv - float2(radiusUV.x, 0.0);
        if (leftUV.x >= halfTexel.x && leftUV.y >= halfTexel.y
            && leftUV.x <= 1.0 - halfTexel.x && leftUV.y <= 1.0 - halfTexel.y)
        {
            leftSample = tex2Dlod(EFX_USRR_CurrentPoint, float4(leftUV, 0.0, 0.0));
            if (leftSample.a > 0.0)
            {
                leftDepth = EFX_SampleDepth(leftUV);
                leftNormal = EFX_VL_USRRNormalAt(leftUV);
            }
        }
        const float2 rightUV = uv + float2(radiusUV.x, 0.0);
        if (rightUV.x >= halfTexel.x && rightUV.y >= halfTexel.y
            && rightUV.x <= 1.0 - halfTexel.x && rightUV.y <= 1.0 - halfTexel.y)
        {
            rightSample = tex2Dlod(EFX_USRR_CurrentPoint, float4(rightUV, 0.0, 0.0));
            if (rightSample.a > 0.0)
            {
                rightDepth = EFX_SampleDepth(rightUV);
                rightNormal = EFX_VL_USRRNormalAt(rightUV);
            }
        }
        const float2 upUV = uv - float2(0.0, radiusUV.y);
        if (upUV.x >= halfTexel.x && upUV.y >= halfTexel.y
            && upUV.x <= 1.0 - halfTexel.x && upUV.y <= 1.0 - halfTexel.y)
        {
            upSample = tex2Dlod(EFX_USRR_CurrentPoint, float4(upUV, 0.0, 0.0));
            if (upSample.a > 0.0)
            {
                upDepth = EFX_SampleDepth(upUV);
                upNormal = EFX_VL_USRRNormalAt(upUV);
            }
        }
        const float2 downUV = uv + float2(0.0, radiusUV.y);
        if (downUV.x >= halfTexel.x && downUV.y >= halfTexel.y
            && downUV.x <= 1.0 - halfTexel.x && downUV.y <= 1.0 - halfTexel.y)
        {
            downSample = tex2Dlod(EFX_USRR_CurrentPoint, float4(downUV, 0.0, 0.0));
            if (downSample.a > 0.0)
            {
                downDepth = EFX_SampleDepth(downUV);
                downNormal = EFX_VL_USRRNormalAt(downUV);
            }
        }
    }

    reservoirState = EFX_USRR_ResolveCandidates(
        current, uv, EFX_VL_FrameCount, centerDepth, centerNormal,
        previousReservoir, previousMeta, previousNormal, motion, motionPublished,
        leftSample, leftDepth, leftNormal, rightSample, rightDepth, rightNormal,
        upSample, upDepth, upNormal, downSample, downDepth, downNormal,
        settings0, settings1, true, true, weightSum);
}

float4 EFX_VL_USRRCompositePS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    const float4 source = EFX_SampleColor(uv);
    const float4 current = tex2Dlod(EFX_USRR_CurrentPoint, float4(EFX_ClampUV(uv), 0.0, 0.0));
    float3 contribution = current.rgb;
    const float4 fw0 = EFX_Kernel_Texel(0);
    const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_VL_FrameCount);
    if (frameworkActive && current.a > 0.0)
    {
        const float4 settings0 = EFX_Kernel_Texel(13);
        if (settings0.x > 0.5)
        {
            const float4 state = tex2Dlod(EFX_USRR_ResolvedPoint, float4(EFX_ClampUV(uv), 0.0, 0.0));
            const float weight = tex2Dlod(EFX_USRR_WeightsPoint, float4(EFX_ClampUV(uv), 0.0, 0.0)).r;
            if (state.a > 0.0 && weight > 0.0)
                contribution = EFX_USRR_EstimateMode(state, weight, true);
        }
    }
    return float4(source.rgb + contribution, source.a);
}

void EFX_VL_USRRStorePS(float4 pos : SV_Position, float2 uv : TEXCOORD,
                        out float4 historyOut : SV_Target0,
                        out float4 metaOut : SV_Target1,
                        out float2 normalOut : SV_Target2)
{
    const float tag = EFX_FrameTag(EFX_VL_FrameCount);
    const float epoch = EFX_FrameEpoch(EFX_VL_FrameCount);
    const float invalidTag = -(tag + 1.0);
    const float4 current = tex2Dlod(EFX_USRR_CurrentPoint, float4(EFX_ClampUV(uv), 0.0, 0.0));
    const float4 state = tex2Dlod(EFX_USRR_ResolvedPoint, float4(EFX_ClampUV(uv), 0.0, 0.0));
    const float weight = tex2Dlod(EFX_USRR_WeightsPoint, float4(EFX_ClampUV(uv), 0.0, 0.0)).r;
    const float4 fw0 = EFX_Kernel_Texel(0);
    const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_VL_FrameCount);
    const float4 settings0 = frameworkActive ? EFX_Kernel_Texel(13) : 0.0.xxxx;
    // Lazy fetches: depth and normal are read only for a texel that can
    // become a history record (HLSL && does not short-circuit, so the gate
    // is an explicit branch).
    float depth = 0.0;
    float3 receiverNormal = 0.0.xxx;
    [branch] if (EFX_VL_FrameCount > 0 && frameworkActive && settings0.x > 0.5
        && current.a > 0.0 && state.a > 0.0 && weight > 0.0)
    {
        depth = EFX_SampleDepth(uv);
        receiverNormal = EFX_VL_USRRNormalAt(uv);
    }
    const bool valid = EFX_VL_FrameCount > 0 && frameworkActive && settings0.x > 0.5
        && current.a > 0.0 && state.a > 0.0 && weight > 0.0
        && depth < 0.99999 && dot(receiverNormal, receiverNormal) > 1.0e-4;
    if (!valid)
    {
        historyOut = 0.0.xxxx;
        metaOut = float4(0.0, invalidTag, epoch, 0.0);
        normalOut = float2(2.0, 2.0);
        return;
    }
    historyOut = float4(state.rgb, weight);
    metaOut = float4(depth, tag, epoch, EFX_USRR_EncodeHistoryMeta(state.a));
    normalOut = EFX_USRR_EncodeNormal(receiverNormal);
}

technique EchelonFX_VirtualLights <
    enabled = false;
    ui_label = "EchelonFX | Virtual Lights";
    ui_tooltip =
        "****************************************************************\n"
        "*                                                              *\n"
        "*                  EchelonFX | Virtual Lights                  *\n"
        "*                                                              *\n"
        "****************************************************************\n"
        "\n"
        "Description:\n"
        "Adds up to three configurable screen-space lights with\n"
        "optional depth-based visibility and volumetric scattering.\n"
        "\n"
        "Implementations:\n"
        "1. Virtual Light Sources: Configure up to three lights\n"
        "   independently, including position, color, intensity, size,\n"
        "   and animation.\n"
        "\n"
        "2. Binary Occlusion Rays (Ray Tracing): Uses a low-cost hard\n"
        "   visibility test.\n"
        "\n"
        "3. Standard Ray Tracing (Light-Shaft Occlusion): Adds partial\n"
        "   visibility attenuation for thin and shallow blockers.\n"
        "\n"
        "4. Volumetric Raymarching (Ray Tracing): Samples in-scattered\n"
        "   light along the visibility ray.\n"
        "\n"
        "Usage:\n"
        "Ray-based visibility requires usable game depth and the\n"
        "Framework Ray Tracing control. A light's shaft contribution is\n"
        "enabled by setting its Shaft Intensity above zero; there is no\n"
        "separate shaft-enable switch.\n"
        "\n"
        "****************************************************************";
    ui_category_order = "Virtual Lights\0Virtual Light 1\0Virtual Light 2\0Virtual Light 3\0Blending\0Film Grain\0Depth Buffer\0Ray Tracing\0Adaptive Sampling\0Motion Vectors\0Chromatic Aberration\0Debanding & Dithering\0Debug\0";
>
{
    pass VirtualLightsAnchor { RenderTarget = EFX_VL_AnchorTex; VertexShader = PostProcessVS; PixelShader = EFX_VL_AnchorPS; }
    pass VirtualLightsAnchorSave { RenderTarget = EFX_VL_AnchorHistTex; VertexShader = PostProcessVS; PixelShader = EFX_VL_AnchorSavePS; }
    pass VirtualLightsShaftEstimateHalf
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_VL_ShaftEstimateHalfPS;
        RenderTarget0 = EFX_VL_HalfDepthGuide;
        RenderTarget1 = EFX_VL_HalfLight1Source;
        RenderTarget2 = EFX_VL_HalfLight2Source;
        RenderTarget3 = EFX_VL_HalfLight3Source;
    }
    pass VirtualLightsShaftEstimateQuarter
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_VL_ShaftEstimateQuarterPS;
        RenderTarget0 = EFX_VL_QuarterDepthGuide;
        RenderTarget1 = EFX_VL_QuarterLight1Source;
        RenderTarget2 = EFX_VL_QuarterLight2Source;
        RenderTarget3 = EFX_VL_QuarterLight3Source;
    }
    pass VLUSRRLayer
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_VL_USRRLayerPS;
        RenderTarget0 = EchelonFX_USRR_Current;
        RenderTarget1 = EchelonFX_USRR_NormalCurrent;
    }

    pass VLUSRRResolve
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_VL_USRRResolvePS;
        RenderTarget0 = EchelonFX_USRR_Resolved;
        RenderTarget1 = EchelonFX_USRR_Weights;
    }
    pass VLUSRRComposite { VertexShader = PostProcessVS; PixelShader = EFX_VL_USRRCompositePS; }
    pass VLUSRRStore
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_VL_USRRStorePS;
        RenderTarget0 = EchelonFX_VL_USRR_History;
        RenderTarget1 = EchelonFX_VL_USRR_HistoryMeta;
        RenderTarget2 = EchelonFX_VL_USRR_HistoryNormal;
    }

}

