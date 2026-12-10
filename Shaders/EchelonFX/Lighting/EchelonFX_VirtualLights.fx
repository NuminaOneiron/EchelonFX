/*===============================================================================

 _____     _          _             _______  __
| ____|___| |__   ___| | ___  _ __ |  ___\ \/ /
|  _| / __| '_ \ / _ \ |/ _ \| '_ \| |_   \  /
| |__| (__| | | |  __/ | (_) | | | | _|  /  \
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

Adds three configurable screen-space light sources with independent
positioning, lighting, color and animation controls.

===============================================================================*/


#include "../Core/EchelonFX_Kernel.fxh"
#include "../Core/EchelonFX_RayTracingState.fxh"
#include "../Core/EchelonFX_AdaptiveSampling.fxh"
#include "../Core/EchelonFX_Compositing.fxh"
#include "../Core/EchelonFX_FilmGrain.fxh"
#include "../Core/EchelonFX_ChromaticAberration.fxh"
#include "../Core/EchelonFX_HighlightCore.fxh"
#include "../Core/EchelonFX_VolumetricCore.fxh"
#include "../Core/EchelonFX_VolumetricNoiseColor.fxh"
#include "../Core/EchelonFX_VolumetricVirtualLightsCore.fxh"
#include "../Core/EchelonFX_RayTracing.fxh"
#include "../Core/EchelonFX_RayTracingSpatial.fxh"

#include "../Core/EchelonFX_Motion.fxh"

// ===========================================================================
// World-anchor integration textures: 3x1 RGBA16F, one texel per light.
// Texel N.xy accumulates the motion-compensated screen offset (UV units)
// for light N+1 while it is world-anchored; non-world anchors snap to 0.
// The pre-pass reads the history, writes the current state and a save pass
// copies it back (the suite's pivot-tracker ping-pong - a pass never samples
// its own render target).
// ===========================================================================
texture EFX_VL_AnchorTex { Width = 3; Height = 1; Format = RGBA16F; };
texture EFX_VL_AnchorHistTex { Width = 3; Height = 1; Format = RGBA16F; };
sampler2D EFX_VL_AnchorSampler { Texture = EFX_VL_AnchorTex; AddressU = Clamp; AddressV = Clamp; };
sampler2D EFX_VL_AnchorHistSampler { Texture = EFX_VL_AnchorHistTex; AddressU = Clamp; AddressV = Clamp; };

// Frame counter for the shared freshness-aware framework-active verdict (the
// same hidden framecount source every other EchelonFX effect declares; feeds
// EFX_Kernel_FrameworkActive, which validates the framework's per-frame
// freshness record so a framework disabled in the ReShade panel deactivates
// every framework-driven consumer path here too).
uniform int EFX_VL_FrameCount < source = "framecount"; hidden = true; >;

// ===========================================================================
// 1. Virtual Lights (the primary group: the master toggle and the quality
//    ladder first, then the two shared scene responses every volumetric
//    lighting effect carries in the same primary-group position -
//    Atmospheric Perspective and Scene Luminance Adaptation - directly after
//    Quality, before the per-light groups. There is no global CA Visibility
//    gate here - the CA Visibility control lives in each
//    "Virtual Light N: Color" section as a per-light ADDITIVE enhancement of
//    the centralized Chromatic Aberration fringe, the suite's per-feature CA

//    Response" and "Virtual Lights: Atmosphere" radio header sections were
//    dissolved into the per-light Lighting / Color configurations - each
//    virtual light manages its own scene response and atmosphere)
// ===========================================================================

uniform bool EFX_VL_Enable <
    ui_category = "Virtual Lights";
    ui_label = "Enable Virtual Lights";
    ui_tooltip = "******************************************************************************\n*                                                                            *\n*                         EchelonFX | Virtual Lights                         *\n*                                                                            *\n******************************************************************************\n\n* Description:                                                               *\n* Adds configurable screen-space light sources with independent positioning, *\n* illumination, color and animation controls.                                *\n\n* Implementations:                                                           *\n* 1. Virtual Light Sources: Configure each screen-space source               *\n*                           independently, including its anchor, shape,      *\n*                           intensity, color and animation.                  *\n\n* Usage:                                                                     *\n* When disabled, the effect bypasses its light contribution,                 *\n* chromatic-aberration fringe and anchor integration.                        *\n******************************************************************************";
 ui_category_closed = 1;> = false;

uniform int EFX_VL_Quality <
    ui_category = "Virtual Lights";
    ui_label = "Quality";
    ui_type = "combo";
    ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0";
    ui_tooltip = "Computational fidelity of the per-light occlusion march. Performance =\n4 depth probes per light; Balanced = 6; Quality = 8; Ultra = 12. The\nmarch budget scales further through the Adaptive Sampling policy.\nQuality scales cost/fidelity, never light intensity. Global follows\nthe shared quality level of the 'EchelonFX | Framework' effect.";
> = 1;

// The two shared scene responses of the Volumetric Fog / Dust principles,
// carried by every EchelonFX volumetric lighting effect in the same primary-
// group position (directly after Quality, before the section headers):
// Atmospheric Perspective and Scene Luminance Adaptation. Both route through
// the shared EFX_VCore_ cores in Core/EchelonFX_Common.fxh and both default
// to 0 (bit-identical neutrality).

uniform float EFX_VL_AtmosphericPerspective <
    __UNIFORM_SLIDER_FLOAT1
    ui_category = "Virtual Lights";
    ui_label = "Atmospheric Perspective";
    ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_tooltip = "Depth-shaped scattering response: each light's luminous glow builds\ntoward the far end of its own depth span - the aerial-perspective law,\natmosphere accumulates with distance - so a light near the camera\nplane (little atmosphere crossed) keeps a subdued halo while a light\ndeep in the scene carries the full glow. The light's Position Z depth\nplane is the span anchor. 0 (the default) keeps every light's\nscattering response depth-uniform.";
> = 0.0;

uniform float EFX_VL_SceneLuminanceAdaptation <
    __UNIFORM_SLIDER_FLOAT1
    ui_category = "Virtual Lights";
    ui_label = "Scene Luminance Adaptation";
    ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_tooltip = "How strongly the lights adapt to the scene's tone-mapped brightness\n(the shared core both Volumetric Fog and Dust consume): dark scenes\ncarry dimmer virtual lights, bright scenes brighter (the lights quiet\nin the dark instead of glowing artificially). Applied once to the\naccumulated light field of all three lights after every per-light\nresponse and per-light atmospheric coloring. 0 (the default) disables\nthe adaptation.";
> = 0.0;

// ===========================================================================
// 2. Virtual Light 1 (one parent group per light: the enable toggle
//    first, then the Positioning / Lighting / Color / Animation radio header
//    sections inside the group; the Lighting section opens with this light's
//    own scene response controls and the Color section closes with its own

// ===========================================================================

uniform bool  EFX_VL_Light1Enable       < ui_category = "Virtual Light 1"; ui_label = "Enable Virtual Light 1"; ui_tooltip = "Toggle the first virtual light source on or off. When off, the light's\npositioning, animation, illumination and occlusion march are all\nbypassed for this slot (no shader cost beyond the enable check), and\nits world-anchor accumulator snaps to zero.";  ui_category_closed = 1;> = false;

uniform int EFX_VL_Light1PositioningHeader <
    ui_type = "radio"; ui_category = "Virtual Light 1"; ui_label = " "; ui_text = "\nVirtual Light 1 : Positioning";
    ui_tooltip = "Section label, not a functional control. The settings below configure\npositioning.";
> = 0;

uniform int   EFX_VL_Light1Space        < ui_category = "Virtual Light 1"; ui_label = "Positioning Space"; ui_type = "combo"; ui_items = "View Space (Camera-Relative)\0World Space (Motion-Anchored)\0Screen Space (Display-Fixed)\0"; ui_tooltip = "The coordinate space of the light's Position. View Space\n(Camera-Relative): the default behavior - X/Y are NDC-like (-1 =\nleft/bottom, +1 = right/top) in the aspect-corrected view frustum and\nZ is the normalized depth plane, so the light moves with the camera.\nWorld Space (Motion-Anchored): the light's screen anchor integrates\nthe shared motion-vector provider's camera-motion field each frame\n(scaled by Camera Movement Response below), so the light stays\nanchored to the world while the camera pans; the integration persists\nin a 3x1 anchor texture (one texel per light). Screen Space\n(Display-Fixed): X/Y map directly onto the display (X spans the full\nwidth, Y spans the full height TOP TO BOTTOM - the +1 edge is the\nBOTTOM of the screen) and the light never reacts to camera movement; Z\nstill selects the depth plane for the occlusion march."; > = 0;

uniform float3 EFX_VL_Light1Position    < __UNIFORM_SLIDER_FLOAT3 ui_category = "Virtual Light 1"; ui_label = "Position"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "The light's base position as X/Y/Z coordinates. X/Y are NDC-like: in\nView/World Space (-1 = left/bottom, +1 = right/top in the\naspect-corrected view frustum, converted to true view space via the\nCamera Field of View tangent pair); in Screen Space X/Y map directly\nonto the display (X spans the full width, Y spans the full height TOP\nTO BOTTOM, so +1 = the BOTTOM edge and -1 = the TOP edge). Z is the\nnormalized depth plane (0 = at camera, 1 = far plane) in every space.\nAnimation and the world-anchor integration offset this base position\nat render time."; > = float3(0.0, 0.0, 0.5);

uniform float EFX_VL_Light1Scale        < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Scale"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip = "Global spatial multiplier on the light's footprint: scales the Light\nSize core radius, the Bloom halo radius and the falloff reach\ntogether. 1.0 (the default) keeps the calibrated sizes; 0.25 =\nquarter-size footprint; 4 = quadruple."; > = 1.0;

uniform float EFX_VL_Light1CameraResponse < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Camera Movement Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Scales this light's World Space anchor compensation. Requires Enable\nVirtual Lights on, this light enabled with nonzero Intensity,\nPositioning Space = World Space, and the Framework's Motion Vectors\nprovider enabled and publishing valid current-frame vectors. The\nresponse is applied once during anchor integration; the accumulated\noffset is consumed unscaled by the render pass. 0 follows the camera;\n1 fully follows the published motion."; > = 1.0;

uniform int EFX_VL_Light1LightHeader < ui_type = "radio"; ui_category = "Virtual Light 1"; ui_label = " "; ui_text = "\nVirtual Light 1 : Light Response"; ui_tooltip = "Section label, not a functional control. The settings below configure\nlight response."; > = 0;

uniform float  EFX_VL_Light1Intensity   < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Intensity"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.01; ui_tooltip = "Overall brightness of this light. 0 disables the light and skips its\nocclusion march; higher values increase its emitted contribution."; > = 0.0;

uniform float  EFX_VL_Light1Size        < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Light Size"; ui_min = 0.0; ui_max = 0.5; ui_step = 0.01; ui_tooltip = "The light's core radius (the tight disc around the source point), in\nfractions of the screen's larger dimension and scaled by the\nPositioning Scale. 0 (the default) keeps the default rendering (no\nhard core - the glow is the pure Bloom halo); 0.05 = a small sun-like\ndisc; 0.5 = a huge core."; > = 0.0;

uniform float  EFX_VL_Light1Softness    < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Softness"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "The light's edge softness (penumbra). 0 = hard edge; 1.0 = fully soft\ngradient. Controls the smoothstep transition at the glow's boundary\n(both the core disc and the bloom falloff)."; > = 0.5;

uniform float  EFX_VL_Light1Bloom       < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Bloom Radius"; ui_min = 0.0; ui_max = 0.5; ui_step = 0.01; ui_tooltip = "The light's bloom halo radius (the spatial extent of the wide\nscattered glow), in fractions of the screen's larger dimension and\nscaled by the Positioning Scale. The halo's ENERGY is the product of\nScattering Intensity and Glow Intensity (its spatial extent is this\nradius alone). 0 = point light (no halo); 0.15 (the default) = a\nmoderate halo; 0.5 = a wide diffuse glow."; > = 0.15;

uniform float  EFX_VL_Light1Luminescence< __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Luminescence"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "How much the light responds to scene brightness (the scene-brightness\nreactivity). At 0 the light is independent of scene brightness; at 1.0\nthe light's contribution is boosted where the scene is bright (the\nlight glows brighter against illuminated scene areas)."; > = 0.0;

uniform float  EFX_VL_Light1Attenuation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Distance Attenuation"; ui_min = 0.0; ui_max = 8.0; ui_step = 0.05; ui_tooltip = "The inverse falloff of the light over its view-space distance to the\nshading pixel: the contribution divides by (1 + distance x\nAttenuation). 0 (the default) disables the falloff entirely (uniform\nglow); higher values make the light fall off realistically with scene\ndistance, so nearby geometry receives most of the illumination."; > = 0.0;

uniform float  EFX_VL_Light1DepthPerception     < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Depth Perception"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "THIS light's depth-band attenuation (the Volumetric depth-perception\nprinciple): the light's contribution fades across pixels whose depth\nleaves the light's own Z plane, so a light resting on a background\nwall does not glow over foreground objects crossing it. 0 (the\ndefault) disables the band (depth-uniform glow); 1.0 applies the full\nattenuation across a 0.25 normalized-depth span."; > = 0.0;

uniform float  EFX_VL_Light1AmbientResponse     < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Ambient Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "How much the scene's overall ambient brightness lifts THIS light's\nbaseline intensity. At 0 the light is at its raw intensity; at 1.0 the\nlight receives up to double intensity in the brightest scene regions\n(the scene's ambient brightness amplifies the glow). This light's\nbrightness reactivity, distinct from its Luminescence slider."; > = 0.0;

uniform float  EFX_VL_Light1SurfaceResponse < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Surface Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "THIS light's surface interaction: re-weights the light's emission by\nthe reflectance of the surface it lands on (the pixel's own scene\ncolor, normalized by its brightest channel) - a red-lit wall keeps the\nred glow and absorbs the green/blue, a white surface returns the\nemission unchanged, so the light ILLUMINATES the scene's own palette\ninstead of painting over it (the refined light-surroundings\ninteraction). Energy-never-increasing: every factor lies in [0,1], so\nthe modulated glow can only be re-weighted toward the surface's\npalette, never amplified; genuinely black surfaces keep the emission\nunchanged (no false vanish). 0 (the default) keeps the pure additive\nglow (bit-identical); 1.0 is the fully albedo-modulated illumination.\nApplied as the final stage of this light's color chain, after the\natmospheric coloring."; > = 0.0;

uniform float  EFX_VL_Light1Glow < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Glow Intensity"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip = "THIS light's independent GLOW control: the energy multiplier on the\nbloom halo (the direct bloom read around the source), decoupled from\nthe volumetric in-scatter that Scattering Intensity also drives. The\nhalo's energy is the product of Scattering Intensity and this slider -\nthe atmospheric medium (Scattering above 0) must exist for the halo to\nexist, and Glow then shapes how brightly the direct bloom radiates\nthrough it: 1.0 gives the calibrated halo response; 0 (the default)\nremoves the direct bloom read while keeping the Light Size core and\nthe volumetric raymarched in-scatter; 2 doubles the halo against an\nunchanged in-scatter. Independent of Bloom Radius (the halo's spatial\nextent), Light Size (the source disc) and Intensity (the total\nemission scale)."; > = 0.0;

uniform float  EFX_VL_Light1Scattering          < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Scattering Intensity"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.01; ui_tooltip = "Strength of this light's scattered halo and volumetric in-scattering.\n0 disables scattered radiance; higher values increase the glow. The\nsource core is unaffected."; > = 0.0;

uniform float  EFX_VL_Light1BrightnessThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Brightness Threshold"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip = "THIS light's scene luminance threshold above which its luminescence\nresponse activates. Scene pixels brighter than this threshold drive\nthis light's Luminescence response (its contribution is boosted where\nthe scene is bright, creating the reactive glow). Each light resolves\nits own gate through the shared BrightnessGate core. 0.65 is the\nbalanced default."; > = 0.65;

uniform float  EFX_VL_Light1LuminanceResponse   < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Luminance Response"; ui_min = 0.0; ui_max = 3.0; ui_step = 0.01; ui_tooltip = "Scales this light scene-brightness response. 0 ignores scene\nluminance; 1.0 is unit response; 1.2 is the shared default, and higher\nvalues amplify the response."; > = 1.2;

uniform float  EFX_VL_Light1LightingContrast < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Lighting Contrast"; ui_min = 0.25; ui_max = 2.0; ui_step = 0.05; ui_tooltip = "Shapes THIS light's scene-driven response after its Brightness\nThreshold gate. Below 1 flattens the response; above 1 makes bright\nregions contribute more strongly and dim regions less. The light's\nbase emission and spatial falloff are unaffected. 1.0 preserves the\ncurrent lighting response."; > = 1.0;

uniform float  EFX_VL_Light1Anisotropy          < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Anisotropy"; ui_min = -0.85; ui_max = 0.85; ui_step = 0.01; ui_tooltip = "THIS light's Henyey-Greenstein phase function asymmetry, routed\nthrough the shared phase-response core (the same law the Volumetric\nFog and Dust consumers use). Positive values produce\nforward-scattering (the glow concentrates in the direction of bright\nscene content); negative values back-scatter; 0 (the default) is\nisotropic and costs nothing."; > = 0.0;

uniform int EFX_VL_Light1HighlightsHeader < ui_type = "radio"; ui_category = "Virtual Light 1"; ui_label = " "; ui_text = "\nVirtual Light 1 : Highlights"; ui_tooltip = "Section label, not a functional control. The settings below configure\nhighlights."; > = 0;

uniform float  EFX_VL_Light1Highlights      < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Highlights"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Creates HIGHLIGHTS on objects blocking THIS light's rays (the streaks\nthat wrap around an occluder's silhouette). The light sits at its\nscene position; scene objects occlude it and its glow passes AROUND\nthe occluder's silhouette as a halo. Highlights boosts this light's\nown resolved field at depth-discontinuity edges (occluder boundaries)\nso these around-the-object streaks create visible highlights on the\noccluding objects. INDEPENDENT of Intensity (which scales the emission\n- the two are orthogonal: Intensity controls how much light reaches\nthe screen; Highlights controls where, around occluders, that light\nconcentrates). SCENE-LUMINESCENCE LINKAGE: the highlight rides this\nlight's resolved luminance response - the same Brightness Threshold /\nLuminescence / Henyey-Greenstein chain that scales the light's own\ncontribution - so when the scene-luminescence system reports this\nlight contributes nothing (dark scene, luminance gate closed), the\nhighlight edge-boost vanishes with it, exactly like the Adaptive Lens\nShaft Highlights vanish when their flare sprite is invisible. 0 (the\ndefault) = no edge boost (the field is the diffuse glow unchanged);\n1.0 = the maximum edge boost (the around-object streaks dominate).\nOnly impacts this light's contribution - the other lights and every\nother system are unaffected."; > = 0.0;

uniform float  EFX_VL_Light1HighlightThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Highlight Threshold"; ui_min = 0.0; ui_max = 0.95; ui_step = 0.01; ui_tooltip = "Minimum brightness of THIS light's resolved field required for its\noccluder-edge highlight enhancement. Independent of Highlights (the\nboost intensity), the light's base Intensity and the scene Brightness\nThreshold (the separate luminescence gate). 0 disables threshold\nqualification and preserves the existing highlight result."; > = 0.0;

uniform float  EFX_VL_Light1HighlightSpread < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Highlight Spread"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Widens THIS light's highlight edge-detection kernel, extending the\nhighlight radius around the occluder's silhouette (a\nsub-surface-scattering-like outward bleed). 0 (the default) keeps the\n1-pixel cross kernel; 1.0 triples the kernel radius. Each light\nspreads independently - the kernel is fetched per light, only while\nthis light's Highlights slider is above 0."; > = 0.0;

uniform float  EFX_VL_Light1HighlightScattering < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Highlight Scattering"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Softens THIS light's highlight edges (an SSS-like diffusion): feathers\nthe highlight into the surrounding glow instead of the hard linear\nramp. 0 (the default) keeps the linear saturate(edgeMagnitude x 20)\nramp; higher values widen the smoothstep transition."; > = 0.0;

uniform float  EFX_VL_Light1HighlightThickness < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Highlight Thickness"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Dilates THIS light's highlight band outward from the occluder's\nsilhouette (the sub-surface-scatter band width): a second, wider\ndepth-edge cross is max'd into the detection, so the full-strength\nhighlight extends up to 3x farther around the occluder while the base\ncross keeps the crisp detection. Independent of Highlight Spread (the\ndetection reach) and Highlight Scattering (the ramp feather). 0 (the\ndefault) keeps the exact default band (bit-identical - the dilation\nfetches never execute); 1.0 is the widest band. Each light dilates\nindependently - the extra 4 depth fetches run per light, only while\nthis light's Highlights slider is above 0 and Thickness is above 0."; > = 0.0;

uniform float  EFX_VL_Light1HighlightOcclusion < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Highlight Occlusion"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Selects which side of the occluder's silhouette THIS light's highlight\nlands on (how the highlight interacts with the object's edge and the\nsurrounding environment). 0.5 (the default) keeps the default\nboth-sides band (bit-identical). 1.0 concentrates the highlight on the\noccluder's own rim - the sub-surface-scatter / rim-light read, the\nlight wrapping onto the object itself. 0.0 moves it to the background\nside of the silhouette - the bounced-light / light-wrap read, the\nlight collecting on the environment behind the occluder. Intermediate\nvalues blend continuously between the two models. Only active while\nthis light's Highlights slider is above 0."; > = 0.5;

uniform float  EFX_VL_Light1HighlightGloss < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Highlight Gloss"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "The energy concentration of THIS light's highlight: 0.5 (the default)\nis the neutral linear concentration (bit-identical); 1.0 tightens the\nconcentration into tight, glossy specular beads at the strongest depth\nedges (a bounded exponent of 4); 0.0 broadens it into a wide, diffuse\nbounce wash (an exponent of 0.25). Combine with Highlight Occlusion\n1.0 for the glossy specular rim read, or Occlusion 0.0 with Gloss 0\nfor the broad bounced-light wash. Only active while this light's\nHighlights slider is above 0."; > = 0.5;

uniform float  EFX_VL_Light1HighlightBloom < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Highlight Bloom"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "THIS light's highlight BLOOM lobe: a wide, soft secondary glow AROUND\nthe main highlight band, simulating the highlight's light bouncing off\nthe occluder's surface and illuminating its surroundings (bounced\nsurface lighting / light wrap). A far-ring depth probe (up to 5x the\ndetection radius) is shaped into a heavily feathered band at HALF the\nmain band's energy ceiling, landing on the same silhouette side as the\nHighlight Occlusion selection and fading with the same Highlight Depth\nBias / Depth Falloff suppression - the glow surrounds the highlight\nwithout ever outshining it. 0 (the default) keeps no bloom lobe\n(bit-identical - the far-ring fetches never execute); 1.0 is the\nwidest, brightest glow. Independent of Highlight Gloss (the main\nband's energy concentration) and Highlight Blur (the main band's\nspatial diffusion). Only active while this light's Highlights slider\nis above 0 - costs 4 extra depth fetches per pixel while engaged. Same\nkernel law as the Adaptive Lens Shaft Highlight Bloom."; > = 0.0;

uniform float  EFX_VL_Light1HighlightBlur < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Highlight Blur"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "THIS light's highlight BLUR: the main band's independent spatial\nsoftening - a diagonal ring (up to 3x the detection radius) is\naveraged with the axial edge response (the 8-neighbor isotropic mean),\nso the band diffuses like light scattered through a frosted medium\n(the sub-surface diffusion read): the peak softens and the extent\nwidens. Different from Highlight Scattering (the intensity-domain ramp\nfeather) and Highlight Thickness (the full-strength band dilation):\nBlur softens the band's spatial PROFILE, Scattering softens its\nintensity transition, Thickness extends it at full strength. 0 (the\ndefault) keeps the crisp axial detection (bit-identical - the diagonal\nfetches never execute); 1.0 is the fullest diffusion. Only active\nwhile this light's Highlights slider is above 0 - costs 4 extra depth\nfetches per pixel while engaged. Same kernel law as the Adaptive Lens\nShaft Highlight Blur."; > = 0.0;

uniform float  EFX_VL_Light1HighlightDepthBias < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Highlight Depth Bias"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "The depth where THIS light's highlight suppression begins (normalized\nlinearized depth): highlights ride at full strength up to this depth\nand fade beyond it. 0.0 (the default) starts the fade from the camera\nplane; higher values extend the full-strength highlight band deeper\ninto the scene before the fade begins."; > = 0.0;

uniform float  EFX_VL_Light1HighlightFalloff < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Highlight Depth Falloff"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip = "The span of THIS light's highlight fade, measured from the Highlight\nDepth Bias above: the suppression is a smoothstep from (bias) to (bias\n+ falloff), so the highlights fade to zero over exactly this depth\nspan. 1.0 (the default) completes the fade across the full remaining\ndepth range; smaller values concentrate the fade into a tight band\nright after the bias; larger values stretch the fade so highlights\nsurvive deeper."; > = 1.0;

uniform int EFX_VL_Light1ColorHeader < ui_type = "radio"; ui_category = "Virtual Light 1"; ui_label = " "; ui_text = "\nVirtual Light 1 : Color Response"; ui_tooltip = "Section label, not a functional control. The settings below configure\ncolor response."; > = 0;

uniform int EFX_VL_Light1ColorPreset < ui_category = "Virtual Light 1"; ui_label = "Color Preset"; ui_type = "combo"; ui_items = "Natural\0Chroma\0Chromaticity Luma\0Luminance Hue\0Source\0Custom"; ui_tooltip = "Natural, Chroma, Chromaticity Luma, Luminance Hue, Source, Custom.\nNatural is the default. The hybrid modes use this light's Color\ncontrol as the palette anchor."; > = 0;

uniform float3 EFX_VL_Light1Color       < ui_category = "Virtual Light 1"; ui_label = "Color"; ui_type = "color"; ui_tooltip = "The light's emitted color tint, in linear RGB (0-1 per channel).\nMultiplied with the Intensity and the glow falloff to produce the\nfinal emitted color. Used when this light's Color Preset is Custom;\nthe default matches this light's Natural preset, so Custom starts\nexactly where Natural is. Warm values like (1.0, 0.85, 0.6) give a\nsunlight-style glow, cool values like (0.6, 0.8, 1.0) give a moonlight\nor screen-glow tint, and saturated values produce neon-style accent\nlights."; > = float3(1.0, 0.85, 0.6);

uniform float  EFX_VL_Light1ColorAdaptation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Color Adaptation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "THIS light's chroma adaptation: progressively couples the light's\nemission color toward the scene's dominant light-source chromaticity\n(the shared 8-tap luminance-weighted ring estimate, fetched once per\npixel for all three lights), keeping the emission's own luminance -\nwarm scene light warms the glow, cool light cools it. Works on top of\nANY Color Preset (unlike the Chroma preset, which replaces the palette\noutright, adaptation blends it continuously), so the light keeps its\ntuned character while inheriting the environment's hue. 0 (the\ndefault) keeps the resolved emission unchanged; 1.0 fully adopts the\ndominant chroma. The shared estimate is fetched only while any light\ncarries an adaptation above 0."; > = 0.0;

uniform float  EFX_VL_Light1ColorScattering      < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Color Scattering"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "THIS light's luminance-preserving scattering tint: drives the light's\nemitted field brightness with the local scene luminance while keeping\nits chroma offsets - bright scene sources genuinely tint this light's\nglow around them (the Volumetric Fog scattering law, routed through\nthe shared ScatteringTint core). 0 (the default) preserves the emitted\ncolor; higher values add more luminance-preserving scene tint."; > = 0.0;

uniform float  EFX_VL_Light1AmbientColorResponse < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Ambient Color Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Blends THIS light's emitted field toward a bounded wide-radius ambient\nestimate of the environment (the shared AmbientColor core - a\nfixed-radius 9-tap pixel-isotropic ring around the pixel, fetched once\nper frame-pixel for all three lights): the light inherits the\nenvironment's chroma and illumination. 0 (the default) keeps the pure\nemitted color. Skipped entirely at 0 (the shared ring's 8 marginal\nfetches never execute while no light carries a response)."; > = 0.0;

uniform float EFX_VL_Light1AtmosphericTint < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Atmospheric Tint"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "THIS light's aerial-perspective color drift: progressively shifts its\nemitted color toward the shared atmospheric palette with depth,\nwithout changing its luminance. Independent of Atmospheric\nPerspective, which shapes the light's scattering intensity. 0 (the\ndefault) keeps the emitted color unchanged."; > = 0.0;

uniform float  EFX_VL_Light1Saturation           < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Saturation"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip = "Chroma shaping of THIS light's emitted field: 1.0 (the default) is\nexactly neutral; below 1.0 the light desaturates toward its own luma\n(cinematic aerial perspective); above 1.0 the chroma is exaggerated\nfor stylized atmospheres. Brightness stays constant (the luma pivot)."; > = 1.0;

uniform float  EFX_VL_Light1CAVisibility < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "CA Visibility"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "THIS light's additive chromatic-aberration enhancement, active while\nOverride Chromatic Aberration is enabled (the same per-feature CA\nVisibility pattern as the Adaptive Lens Sprite / Anamorphic / Vignette\nsliders). At 0 (the default) this light adds no extra fringe; the base\nfringe from the Chromatic Aberration group below still applies across\nthe lights' combined presence and is not gated by this slider. Above\n0, an ADDITIVE copy of the same centralized fringe is applied on top,\nscaled by this visibility and this light's own presence, so the\nper-light fringe lands only where THIS light actually contributes\n(fully bypassed at 0 - no extra fetch cost). The enhancement adds to\nthe base fringe - it never replaces or gates it, and the lights\nilluminate regardless of every CA setting. The master on/off toggle\nfor the entire effect (lights + CA) is Enable Virtual Lights."; > = 0.0;

uniform int EFX_VL_Light1AnimHeader < ui_type = "radio"; ui_category = "Virtual Light 1"; ui_label = " "; ui_text = "\nVirtual Light 1 : Animation"; ui_tooltip = "Section label, not a functional control. The settings below configure\nanimation."; > = 0;

uniform int    EFX_VL_Light1AnimMode    < ui_category = "Virtual Light 1"; ui_label = "Animation"; ui_type = "combo"; ui_items = "Static\0Orbit\0Drift\0Pulse\0Drift + Turbulence\0Drift + Gusts\0Drift + Turbulence + Gusts\0"; ui_tooltip = "Automated movement mode. Static = no movement; Orbit = the light\norbits around its base position (a circular sweep of radius 0.25 x\nMotion Strength in normalized screen space); Drift = the light drifts\nalong a smooth sinusoidal (Lissajous) path; Pulse = the light pulses\nin intensity (no position change); the three Drift combinations layer\nthe shared Turbulence and Gust envelopes (the Volumetric Dust motion\nmodel: turbulence displaces the path through value-noise flow, gusts\nsurge the intensity and push the drift direction in periodic wind\npulses)."; > = 0;

uniform float  EFX_VL_Light1AnimSpeed   < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Anim Speed"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip = "The animation speed multiplier for the selected movement mode (and the\nshared turbulence/gust envelopes)."; > = 0.3;

uniform float  EFX_VL_Light1AnimStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 1"; ui_label = "Motion Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Scales the amplitude of the selected movement mode (the orbit radius,\nthe drift reach, the turbulence displacement and the Pulse intensity\nmodulation alike - the pulse envelope rides this strength). 1.0 (the\ndefault) keeps the calibrated amplitudes; 0 collapses the movement AND\nthe pulse to a static, constant-intensity anchor."; > = 1.0;

uniform float EFX_VL_Light1Turbulence <
    __UNIFORM_SLIDER_FLOAT1
    ui_category = "Virtual Light 1";
    ui_label = "Turbulence";
    ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_tooltip = "THIS light's turbulence envelope (the Volumetric Dust motion model): a\nvalue-noise flow field displaces the animated light path, so the\nmovement reads as organic air response instead of a pure Lissajous\ncurve. Consumed by this light's Drift + Turbulence and Drift +\nTurbulence + Gusts animation modes; scaled by its Motion Strength.";
> = 0.35;

uniform float EFX_VL_Light1Gusts <
    __UNIFORM_SLIDER_FLOAT1
    ui_category = "Virtual Light 1";
    ui_label = "Gusts";
    ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_tooltip = "THIS light's gust envelope (the Volumetric Dust motion model):\nperiodic wind surges lift the light's intensity and push its drift\ndirection in believable pulses. Consumed by this light's Drift + Gusts\nand Drift + Turbulence + Gusts animation modes; scaled by its Motion\nStrength.";
> = 0.3;


// --- Virtual Light 1: Positioning ---


// --- Virtual Light 1: Lighting ---

// Light Response lists source geometry before scene-lighting response.


// Shared color-atmosphere controls use the same order as Volumetric Fog and Dust.


// Per-light additive CA Visibility: it enhances the base fringe only
// where this light contributes and is fully bypassed at zero.


// Unique per-light shaft highlights: kept after all shared spatial,
// lighting, color-atmosphere and animation controls. Highlights defaults to zero.


// ===========================================================================
// 3. Virtual Light 2 (one parent group per light: the enable toggle
//    first, then the Positioning / Lighting / Color / Animation radio header
//    sections inside the group)
// ===========================================================================

uniform bool  EFX_VL_Light2Enable       < ui_category = "Virtual Light 2"; ui_label = "Enable Virtual Light 2"; ui_tooltip = "Toggle the second virtual light source on or off. When off, the\nlight's positioning, animation, illumination and occlusion march are\nall bypassed for this slot (no shader cost beyond the enable check),\nand its world-anchor accumulator snaps to zero.";  ui_category_closed = 1;> = false;

uniform int EFX_VL_Light2PositioningHeader <
    ui_type = "radio"; ui_category = "Virtual Light 2"; ui_label = " "; ui_text = "\nVirtual Light 2 : Positioning";
    ui_tooltip = "Section label, not a functional control. The settings below configure\npositioning.";
> = 0;

uniform int   EFX_VL_Light2Space        < ui_category = "Virtual Light 2"; ui_label = "Positioning Space"; ui_type = "combo"; ui_items = "View Space (Camera-Relative)\0World Space (Motion-Anchored)\0Screen Space (Display-Fixed)\0"; ui_tooltip = "The coordinate space of the light's Position. View Space\n(Camera-Relative): the default behavior - X/Y are NDC-like (-1 =\nleft/bottom, +1 = right/top) in the aspect-corrected view frustum and\nZ is the normalized depth plane, so the light moves with the camera.\nWorld Space (Motion-Anchored): the light's screen anchor integrates\nthe shared motion-vector provider's camera-motion field each frame\n(scaled by Camera Movement Response below), so the light stays\nanchored to the world while the camera pans; the integration persists\nin a 3x1 anchor texture (one texel per light). Screen Space\n(Display-Fixed): X/Y map directly onto the display (X spans the full\nwidth, Y spans the full height TOP TO BOTTOM - the +1 edge is the\nBOTTOM of the screen) and the light never reacts to camera movement; Z\nstill selects the depth plane for the occlusion march."; > = 0;

uniform float3 EFX_VL_Light2Position    < __UNIFORM_SLIDER_FLOAT3 ui_category = "Virtual Light 2"; ui_label = "Position"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "The light's base position as X/Y/Z coordinates. X/Y are NDC-like: in\nView/World Space (-1 = left/bottom, +1 = right/top in the\naspect-corrected view frustum, converted to true view space via the\nCamera Field of View tangent pair); in Screen Space X/Y map directly\nonto the display (X spans the full width, Y spans the full height TOP\nTO BOTTOM, so +1 = the BOTTOM edge and -1 = the TOP edge). Z is the\nnormalized depth plane (0 = at camera, 1 = far plane) in every space.\nAnimation and the world-anchor integration offset this base position\nat render time."; > = float3(-0.4, 0.3, 0.6);

uniform float EFX_VL_Light2Scale        < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Scale"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip = "Global spatial multiplier on the light's footprint: scales the Light\nSize core radius, the Bloom halo radius and the falloff reach\ntogether. 1.0 (the default) keeps the calibrated sizes; 0.25 =\nquarter-size footprint; 4 = quadruple."; > = 1.0;

uniform float EFX_VL_Light2CameraResponse < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Camera Movement Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Scales this light's World Space anchor compensation. Requires Enable\nVirtual Lights on, this light enabled with nonzero Intensity,\nPositioning Space = World Space, and the Framework's Motion Vectors\nprovider enabled and publishing valid current-frame vectors. The\nresponse is applied once during anchor integration; the accumulated\noffset is consumed unscaled by the render pass. 0 follows the camera;\n1 fully follows the published motion."; > = 1.0;

uniform int EFX_VL_Light2LightHeader < ui_type = "radio"; ui_category = "Virtual Light 2"; ui_label = " "; ui_text = "\nVirtual Light 2 : Light Response"; ui_tooltip = "Section label, not a functional control. The settings below configure\nlight response."; > = 0;

uniform float  EFX_VL_Light2Intensity   < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Intensity"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.01; ui_tooltip = "Overall brightness of this light. 0 disables the light and skips its\nocclusion march; higher values increase its emitted contribution."; > = 0.0;

uniform float  EFX_VL_Light2Size        < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Light Size"; ui_min = 0.0; ui_max = 0.5; ui_step = 0.01; ui_tooltip = "The light's core radius (the tight disc around the source point), in\nfractions of the screen's larger dimension and scaled by the\nPositioning Scale. 0 (the default) keeps the default rendering (no\nhard core - the glow is the pure Bloom halo); 0.05 = a small sun-like\ndisc; 0.5 = a huge core."; > = 0.0;

uniform float  EFX_VL_Light2Softness    < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Softness"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "The light's edge softness (penumbra). 0 = hard edge; 1.0 = fully soft\ngradient. Controls the smoothstep transition at the glow's boundary\n(both the core disc and the bloom falloff)."; > = 0.5;

uniform float  EFX_VL_Light2Bloom       < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Bloom Radius"; ui_min = 0.0; ui_max = 0.5; ui_step = 0.01; ui_tooltip = "The light's bloom halo radius (the spatial extent of the wide\nscattered glow), in fractions of the screen's larger dimension and\nscaled by the Positioning Scale. The halo's ENERGY is the product of\nScattering Intensity and Glow Intensity (its spatial extent is this\nradius alone). 0 = point light (no halo); 0.15 (the default) = a\nmoderate halo; 0.5 = a wide diffuse glow."; > = 0.15;

uniform float  EFX_VL_Light2Luminescence< __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Luminescence"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "How much the light responds to scene brightness (the scene-brightness\nreactivity). At 0 the light is independent of scene brightness; at 1.0\nthe light's contribution is boosted where the scene is bright (the\nlight glows brighter against illuminated scene areas)."; > = 0.0;

uniform float  EFX_VL_Light2Attenuation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Distance Attenuation"; ui_min = 0.0; ui_max = 8.0; ui_step = 0.05; ui_tooltip = "The inverse falloff of the light over its view-space distance to the\nshading pixel: the contribution divides by (1 + distance x\nAttenuation). 0 (the default) disables the falloff entirely (uniform\nglow); higher values make the light fall off realistically with scene\ndistance, so nearby geometry receives most of the illumination."; > = 0.0;

uniform float  EFX_VL_Light2DepthPerception     < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Depth Perception"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "THIS light's depth-band attenuation (the Volumetric depth-perception\nprinciple): the light's contribution fades across pixels whose depth\nleaves the light's own Z plane, so a light resting on a background\nwall does not glow over foreground objects crossing it. 0 (the\ndefault) disables the band (depth-uniform glow); 1.0 applies the full\nattenuation across a 0.25 normalized-depth span."; > = 0.0;

uniform float  EFX_VL_Light2AmbientResponse     < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Ambient Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "How much the scene's overall ambient brightness lifts THIS light's\nbaseline intensity. At 0 the light is at its raw intensity; at 1.0 the\nlight receives up to double intensity in the brightest scene regions\n(the scene's ambient brightness amplifies the glow). This light's\nbrightness reactivity, distinct from its Luminescence slider."; > = 0.0;

uniform float  EFX_VL_Light2SurfaceResponse < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Surface Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "THIS light's surface interaction: re-weights the light's emission by\nthe reflectance of the surface it lands on (the pixel's own scene\ncolor, normalized by its brightest channel) - a red-lit wall keeps the\nred glow and absorbs the green/blue, a white surface returns the\nemission unchanged, so the light ILLUMINATES the scene's own palette\ninstead of painting over it (the refined light-surroundings\ninteraction). Energy-never-increasing: every factor lies in [0,1], so\nthe modulated glow can only be re-weighted toward the surface's\npalette, never amplified; genuinely black surfaces keep the emission\nunchanged (no false vanish). 0 (the default) keeps the pure additive\nglow (bit-identical); 1.0 is the fully albedo-modulated illumination.\nApplied as the final stage of this light's color chain, after the\natmospheric coloring."; > = 0.0;

uniform float  EFX_VL_Light2Glow < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Glow Intensity"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip = "THIS light's independent GLOW control: the energy multiplier on the\nbloom halo (the direct bloom read around the source), decoupled from\nthe volumetric in-scatter that Scattering Intensity also drives. The\nhalo's energy is the product of Scattering Intensity and this slider -\nthe atmospheric medium (Scattering above 0) must exist for the halo to\nexist, and Glow then shapes how brightly the direct bloom radiates\nthrough it: 1.0 gives the calibrated halo response; 0 (the default)\nremoves the direct bloom read while keeping the Light Size core and\nthe volumetric raymarched in-scatter; 2 doubles the halo against an\nunchanged in-scatter. Independent of Bloom Radius (the halo's spatial\nextent), Light Size (the source disc) and Intensity (the total\nemission scale)."; > = 0.0;

uniform float  EFX_VL_Light2Scattering          < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Scattering Intensity"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.01; ui_tooltip = "Strength of this light's scattered halo and volumetric in-scattering.\n0 disables scattered radiance; higher values increase the glow. The\nsource core is unaffected."; > = 0.0;

uniform float  EFX_VL_Light2BrightnessThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Brightness Threshold"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip = "THIS light's scene luminance threshold above which its luminescence\nresponse activates. Scene pixels brighter than this threshold drive\nthis light's Luminescence response (its contribution is boosted where\nthe scene is bright, creating the reactive glow). Each light resolves\nits own gate through the shared BrightnessGate core. 0.65 is the\nbalanced default."; > = 0.65;

uniform float  EFX_VL_Light2LuminanceResponse   < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Luminance Response"; ui_min = 0.0; ui_max = 3.0; ui_step = 0.01; ui_tooltip = "Scales this light scene-brightness response. 0 ignores scene\nluminance; 1.0 is unit response; 1.2 is the shared default, and higher\nvalues amplify the response."; > = 1.2;

uniform float  EFX_VL_Light2LightingContrast < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Lighting Contrast"; ui_min = 0.25; ui_max = 2.0; ui_step = 0.05; ui_tooltip = "Shapes THIS light's scene-driven response after its Brightness\nThreshold gate. Below 1 flattens the response; above 1 makes bright\nregions contribute more strongly and dim regions less. The light's\nbase emission and spatial falloff are unaffected. 1.0 preserves the\ncurrent lighting response."; > = 1.0;

uniform float  EFX_VL_Light2Anisotropy          < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Anisotropy"; ui_min = -0.85; ui_max = 0.85; ui_step = 0.01; ui_tooltip = "THIS light's Henyey-Greenstein phase function asymmetry, routed\nthrough the shared phase-response core (the same law the Volumetric\nFog and Dust consumers use). Positive values produce\nforward-scattering (the glow concentrates in the direction of bright\nscene content); negative values back-scatter; 0 (the default) is\nisotropic and costs nothing."; > = 0.0;

uniform int EFX_VL_Light2HighlightsHeader < ui_type = "radio"; ui_category = "Virtual Light 2"; ui_label = " "; ui_text = "\nVirtual Light 2 : Highlights"; ui_tooltip = "Section label, not a functional control. The settings below configure\nhighlights."; > = 0;

uniform float  EFX_VL_Light2Highlights      < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Highlights"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Creates HIGHLIGHTS on objects blocking THIS light's rays (the streaks\nthat wrap around an occluder's silhouette). The light sits at its\nscene position; scene objects occlude it and its glow passes AROUND\nthe occluder's silhouette as a halo. Highlights boosts this light's\nown resolved field at depth-discontinuity edges (occluder boundaries)\nso these around-the-object streaks create visible highlights on the\noccluding objects. INDEPENDENT of Intensity (which scales the emission\n- the two are orthogonal: Intensity controls how much light reaches\nthe screen; Highlights controls where, around occluders, that light\nconcentrates). SCENE-LUMINESCENCE LINKAGE: the highlight rides this\nlight's resolved luminance response - the same Brightness Threshold /\nLuminescence / Henyey-Greenstein chain that scales the light's own\ncontribution - so when the scene-luminescence system reports this\nlight contributes nothing (dark scene, luminance gate closed), the\nhighlight edge-boost vanishes with it, exactly like the Adaptive Lens\nShaft Highlights vanish when their flare sprite is invisible. 0 (the\ndefault) = no edge boost (the field is the diffuse glow unchanged);\n1.0 = the maximum edge boost (the around-object streaks dominate).\nOnly impacts this light's contribution - the other lights and every\nother system are unaffected."; > = 0.0;

uniform float  EFX_VL_Light2HighlightThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Highlight Threshold"; ui_min = 0.0; ui_max = 0.95; ui_step = 0.01; ui_tooltip = "Minimum brightness of THIS light's resolved field required for its\noccluder-edge highlight enhancement. Independent of Highlights (the\nboost intensity), the light's base Intensity and the scene Brightness\nThreshold (the separate luminescence gate). 0 disables threshold\nqualification and preserves the existing highlight result."; > = 0.0;

uniform float  EFX_VL_Light2HighlightSpread < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Highlight Spread"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Widens THIS light's highlight edge-detection kernel, extending the\nhighlight radius around the occluder's silhouette (a\nsub-surface-scattering-like outward bleed). 0 (the default) keeps the\n1-pixel cross kernel; 1.0 triples the kernel radius. Each light\nspreads independently - the kernel is fetched per light, only while\nthis light's Highlights slider is above 0."; > = 0.0;

uniform float  EFX_VL_Light2HighlightScattering < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Highlight Scattering"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Softens THIS light's highlight edges (an SSS-like diffusion): feathers\nthe highlight into the surrounding glow instead of the hard linear\nramp. 0 (the default) keeps the linear saturate(edgeMagnitude x 20)\nramp; higher values widen the smoothstep transition."; > = 0.0;

uniform float  EFX_VL_Light2HighlightThickness < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Highlight Thickness"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Dilates THIS light's highlight band outward from the occluder's\nsilhouette (the sub-surface-scatter band width): a second, wider\ndepth-edge cross is max'd into the detection, so the full-strength\nhighlight extends up to 3x farther around the occluder while the base\ncross keeps the crisp detection. Independent of Highlight Spread (the\ndetection reach) and Highlight Scattering (the ramp feather). 0 (the\ndefault) keeps the exact default band (bit-identical - the dilation\nfetches never execute); 1.0 is the widest band. Each light dilates\nindependently - the extra 4 depth fetches run per light, only while\nthis light's Highlights slider is above 0 and Thickness is above 0."; > = 0.0;

uniform float  EFX_VL_Light2HighlightOcclusion < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Highlight Occlusion"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Selects which side of the occluder's silhouette THIS light's highlight\nlands on (how the highlight interacts with the object's edge and the\nsurrounding environment). 0.5 (the default) keeps the default\nboth-sides band (bit-identical). 1.0 concentrates the highlight on the\noccluder's own rim - the sub-surface-scatter / rim-light read, the\nlight wrapping onto the object itself. 0.0 moves it to the background\nside of the silhouette - the bounced-light / light-wrap read, the\nlight collecting on the environment behind the occluder. Intermediate\nvalues blend continuously between the two models. Only active while\nthis light's Highlights slider is above 0."; > = 0.5;

uniform float  EFX_VL_Light2HighlightGloss < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Highlight Gloss"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "The energy concentration of THIS light's highlight: 0.5 (the default)\nis the neutral linear concentration (bit-identical); 1.0 tightens the\nconcentration into tight, glossy specular beads at the strongest depth\nedges (a bounded exponent of 4); 0.0 broadens it into a wide, diffuse\nbounce wash (an exponent of 0.25). Combine with Highlight Occlusion\n1.0 for the glossy specular rim read, or Occlusion 0.0 with Gloss 0\nfor the broad bounced-light wash. Only active while this light's\nHighlights slider is above 0."; > = 0.5;

uniform float  EFX_VL_Light2HighlightBloom < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Highlight Bloom"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "THIS light's highlight BLOOM lobe: a wide, soft secondary glow AROUND\nthe main highlight band, simulating the highlight's light bouncing off\nthe occluder's surface and illuminating its surroundings (bounced\nsurface lighting / light wrap). A far-ring depth probe (up to 5x the\ndetection radius) is shaped into a heavily feathered band at HALF the\nmain band's energy ceiling, landing on the same silhouette side as the\nHighlight Occlusion selection and fading with the same Highlight Depth\nBias / Depth Falloff suppression - the glow surrounds the highlight\nwithout ever outshining it. 0 (the default) keeps no bloom lobe\n(bit-identical - the far-ring fetches never execute); 1.0 is the\nwidest, brightest glow. Independent of Highlight Gloss (the main\nband's energy concentration) and Highlight Blur (the main band's\nspatial diffusion). Only active while this light's Highlights slider\nis above 0 - costs 4 extra depth fetches per pixel while engaged. Same\nkernel law as the Adaptive Lens Shaft Highlight Bloom."; > = 0.0;

uniform float  EFX_VL_Light2HighlightBlur < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Highlight Blur"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "THIS light's highlight BLUR: the main band's independent spatial\nsoftening - a diagonal ring (up to 3x the detection radius) is\naveraged with the axial edge response (the 8-neighbor isotropic mean),\nso the band diffuses like light scattered through a frosted medium\n(the sub-surface diffusion read): the peak softens and the extent\nwidens. Different from Highlight Scattering (the intensity-domain ramp\nfeather) and Highlight Thickness (the full-strength band dilation):\nBlur softens the band's spatial PROFILE, Scattering softens its\nintensity transition, Thickness extends it at full strength. 0 (the\ndefault) keeps the crisp axial detection (bit-identical - the diagonal\nfetches never execute); 1.0 is the fullest diffusion. Only active\nwhile this light's Highlights slider is above 0 - costs 4 extra depth\nfetches per pixel while engaged. Same kernel law as the Adaptive Lens\nShaft Highlight Blur."; > = 0.0;

uniform float  EFX_VL_Light2HighlightDepthBias < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Highlight Depth Bias"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "The depth where THIS light's highlight suppression begins (normalized\nlinearized depth): highlights ride at full strength up to this depth\nand fade beyond it. 0.0 (the default) starts the fade from the camera\nplane; higher values extend the full-strength highlight band deeper\ninto the scene before the fade begins."; > = 0.0;

uniform float  EFX_VL_Light2HighlightFalloff < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Highlight Depth Falloff"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip = "The span of THIS light's highlight fade, measured from the Highlight\nDepth Bias above: the suppression is a smoothstep from (bias) to (bias\n+ falloff), so the highlights fade to zero over exactly this depth\nspan. 1.0 (the default) completes the fade across the full remaining\ndepth range; smaller values concentrate the fade into a tight band\nright after the bias; larger values stretch the fade so highlights\nsurvive deeper."; > = 1.0;

uniform int EFX_VL_Light2ColorHeader < ui_type = "radio"; ui_category = "Virtual Light 2"; ui_label = " "; ui_text = "\nVirtual Light 2 : Color Response"; ui_tooltip = "Section label, not a functional control. The settings below configure\ncolor response."; > = 0;

uniform int EFX_VL_Light2ColorPreset < ui_category = "Virtual Light 2"; ui_label = "Color Preset"; ui_type = "combo"; ui_items = "Natural\0Chroma\0Chromaticity Luma\0Luminance Hue\0Source\0Custom"; ui_tooltip = "Natural, Chroma, Chromaticity Luma, Luminance Hue, Source, Custom.\nNatural is the default. The hybrid modes use this light's Color\ncontrol as the palette anchor."; > = 0;

uniform float3 EFX_VL_Light2Color       < ui_category = "Virtual Light 2"; ui_label = "Color"; ui_type = "color"; ui_tooltip = "The light's emitted color tint, in linear RGB (0-1 per channel).\nMultiplied with the Intensity and the glow falloff to produce the\nfinal emitted color. Used when this light's Color Preset is Custom;\nthe default matches this light's Natural preset, so Custom starts\nexactly where Natural is. Warm values like (1.0, 0.85, 0.6) give a\nsunlight-style glow, cool values like (0.6, 0.8, 1.0) give a moonlight\nor screen-glow tint, and saturated values produce neon-style accent\nlights."; > = float3(0.6, 0.8, 1.0);

uniform float  EFX_VL_Light2ColorAdaptation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Color Adaptation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "THIS light's chroma adaptation: progressively couples the light's\nemission color toward the scene's dominant light-source chromaticity\n(the shared 8-tap luminance-weighted ring estimate, fetched once per\npixel for all three lights), keeping the emission's own luminance -\nwarm scene light warms the glow, cool light cools it. Works on top of\nANY Color Preset (unlike the Chroma preset, which replaces the palette\noutright, adaptation blends it continuously), so the light keeps its\ntuned character while inheriting the environment's hue. 0 (the\ndefault) keeps the resolved emission unchanged; 1.0 fully adopts the\ndominant chroma. The shared estimate is fetched only while any light\ncarries an adaptation above 0."; > = 0.0;

uniform float  EFX_VL_Light2ColorScattering      < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Color Scattering"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "THIS light's luminance-preserving scattering tint: drives the light's\nemitted field brightness with the local scene luminance while keeping\nits chroma offsets - bright scene sources genuinely tint this light's\nglow around them (the Volumetric Fog scattering law, routed through\nthe shared ScatteringTint core). 0 keeps the pure emitted color; 0.5\n(the default) applies the default tint."; > = 0.0;

uniform float  EFX_VL_Light2AmbientColorResponse < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Ambient Color Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Blends THIS light's emitted field toward a bounded wide-radius ambient\nestimate of the environment (the shared AmbientColor core - a\nfixed-radius 9-tap pixel-isotropic ring around the pixel, fetched once\nper frame-pixel for all three lights): the light inherits the\nenvironment's chroma and illumination. 0 (the default) keeps the pure\nemitted color. Skipped entirely at 0 (the shared ring's 8 marginal\nfetches never execute while no light carries a response)."; > = 0.0;

uniform float EFX_VL_Light2AtmosphericTint < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Atmospheric Tint"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "THIS light's aerial-perspective color drift: progressively shifts its\nemitted color toward the shared atmospheric palette with depth,\nwithout changing its luminance. Independent of Atmospheric\nPerspective, which shapes the light's scattering intensity. 0 (the\ndefault) keeps the emitted color unchanged."; > = 0.0;

uniform float  EFX_VL_Light2Saturation           < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Saturation"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip = "Chroma shaping of THIS light's emitted field: 1.0 (the default) is\nexactly neutral; below 1.0 the light desaturates toward its own luma\n(cinematic aerial perspective); above 1.0 the chroma is exaggerated\nfor stylized atmospheres. Brightness stays constant (the luma pivot)."; > = 1.0;

uniform float  EFX_VL_Light2CAVisibility < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "CA Visibility"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "THIS light's additive chromatic-aberration enhancement, active while\nOverride Chromatic Aberration is enabled (the same per-feature CA\nVisibility pattern as the Adaptive Lens Sprite / Anamorphic / Vignette\nsliders). At 0 (the default) this light adds no extra fringe; the base\nfringe from the Chromatic Aberration group below still applies across\nthe lights' combined presence and is not gated by this slider. Above\n0, an ADDITIVE copy of the same centralized fringe is applied on top,\nscaled by this visibility and this light's own presence, so the\nper-light fringe lands only where THIS light actually contributes\n(fully bypassed at 0 - no extra fetch cost). The enhancement adds to\nthe base fringe - it never replaces or gates it, and the lights\nilluminate regardless of every CA setting."; > = 0.0;

uniform int EFX_VL_Light2AnimHeader < ui_type = "radio"; ui_category = "Virtual Light 2"; ui_label = " "; ui_text = "\nVirtual Light 2 : Animation"; ui_tooltip = "Section label, not a functional control. The settings below configure\nanimation."; > = 0;

uniform int    EFX_VL_Light2AnimMode    < ui_category = "Virtual Light 2"; ui_label = "Animation"; ui_type = "combo"; ui_items = "Static\0Orbit\0Drift\0Pulse\0Drift + Turbulence\0Drift + Gusts\0Drift + Turbulence + Gusts\0"; ui_tooltip = "Automated movement mode. Static = no movement; Orbit = the light\norbits around its base position (a circular sweep of radius 0.25 x\nMotion Strength in normalized screen space); Drift = the light drifts\nalong a smooth sinusoidal (Lissajous) path; Pulse = the light pulses\nin intensity (no position change); the three Drift combinations layer\nthe shared Turbulence and Gust envelopes (the Volumetric Dust motion\nmodel: turbulence displaces the path through value-noise flow, gusts\nsurge the intensity and push the drift direction in periodic wind\npulses)."; > = 0;

uniform float  EFX_VL_Light2AnimSpeed   < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Anim Speed"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip = "The animation speed multiplier for the selected movement mode (and the\nshared turbulence/gust envelopes)."; > = 0.3;

uniform float  EFX_VL_Light2AnimStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 2"; ui_label = "Motion Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Scales the amplitude of the selected movement mode (the orbit radius,\nthe drift reach, the turbulence displacement and the Pulse intensity\nmodulation alike - the pulse envelope rides this strength). 1.0 (the\ndefault) keeps the calibrated amplitudes; 0 collapses the movement AND\nthe pulse to a static, constant-intensity anchor."; > = 1.0;

uniform float EFX_VL_Light2Turbulence <
    __UNIFORM_SLIDER_FLOAT1
    ui_category = "Virtual Light 2";
    ui_label = "Turbulence";
    ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_tooltip = "THIS light's turbulence envelope (the Volumetric Dust motion model): a\nvalue-noise flow field displaces the animated light path, so the\nmovement reads as organic air response instead of a pure Lissajous\ncurve. Consumed by this light's Drift + Turbulence and Drift +\nTurbulence + Gusts animation modes; scaled by its Motion Strength.";
> = 0.35;

uniform float EFX_VL_Light2Gusts <
    __UNIFORM_SLIDER_FLOAT1
    ui_category = "Virtual Light 2";
    ui_label = "Gusts";
    ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_tooltip = "THIS light's gust envelope (the Volumetric Dust motion model):\nperiodic wind surges lift the light's intensity and push its drift\ndirection in believable pulses. Consumed by this light's Drift + Gusts\nand Drift + Turbulence + Gusts animation modes; scaled by its Motion\nStrength.";
> = 0.3;


// --- Virtual Light 2: Positioning ---


// --- Virtual Light 2: Lighting ---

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

uniform bool  EFX_VL_Light3Enable       < ui_category = "Virtual Light 3"; ui_label = "Enable Virtual Light 3"; ui_tooltip = "Toggle the third virtual light source on or off. When off, the light's\npositioning, animation, illumination and occlusion march are all\nbypassed for this slot (no shader cost beyond the enable check), and\nits world-anchor accumulator snaps to zero.";  ui_category_closed = 1;> = false;

uniform int EFX_VL_Light3PositioningHeader <
    ui_type = "radio"; ui_category = "Virtual Light 3"; ui_label = " "; ui_text = "\nVirtual Light 3 : Positioning";
    ui_tooltip = "Section label, not a functional control. The settings below configure\npositioning.";
> = 0;

uniform int   EFX_VL_Light3Space        < ui_category = "Virtual Light 3"; ui_label = "Positioning Space"; ui_type = "combo"; ui_items = "View Space (Camera-Relative)\0World Space (Motion-Anchored)\0Screen Space (Display-Fixed)\0"; ui_tooltip = "The coordinate space of the light's Position. View Space\n(Camera-Relative): the default behavior - X/Y are NDC-like (-1 =\nleft/bottom, +1 = right/top) in the aspect-corrected view frustum and\nZ is the normalized depth plane, so the light moves with the camera.\nWorld Space (Motion-Anchored): the light's screen anchor integrates\nthe shared motion-vector provider's camera-motion field each frame\n(scaled by Camera Movement Response below), so the light stays\nanchored to the world while the camera pans; the integration persists\nin a 3x1 anchor texture (one texel per light). Screen Space\n(Display-Fixed): X/Y map directly onto the display (X spans the full\nwidth, Y spans the full height TOP TO BOTTOM - the +1 edge is the\nBOTTOM of the screen) and the light never reacts to camera movement; Z\nstill selects the depth plane for the occlusion march."; > = 0;

// Shared camera projection for all three virtual-light anchors and ray marches.
// Declared after the final Positioning Space selector; the UI group is ordered
// after the complete Virtual Light 3 group in the effect's category order.
uniform int EFX_VL_FOVSource < ui_category = "Camera Projection"; ui_label = "Camera Field of View Source"; ui_type = "combo"; ui_items = "Framework\0Custom\0"; ui_tooltip = "Selects the camera field-of-view source. Framework inherits the shared\nvertical field of view while the Framework is active; Custom uses the\nlocal Camera Field of View and Field of View Axis controls. If the\nFramework is inactive, the local values are used as the fallback."; ui_category_closed = 1; > = 0;

uniform float EFX_VL_FieldOfView < __UNIFORM_SLIDER_FLOAT1 ui_category = "Camera Projection"; ui_label = "Camera Field of View"; ui_min = 30.0; ui_max = 120.0; ui_step = 1.0; ui_tooltip = "Local camera field of view in degrees. Used when Camera Field of View\nSource is Custom, or when the Framework is inactive; otherwise the\nFramework vertical field of view is inherited."; > = 75.0;

uniform int EFX_VL_FieldOfViewAxis < ui_category = "Camera Projection"; ui_label = "Field of View Axis"; ui_type = "combo"; ui_items = "Vertical\0Horizontal\0"; ui_tooltip = "Axis convention for the local Camera Field of View. Used when Camera\nField of View Source is Custom, or when the Framework is inactive; the\nFramework field of view is always vertical."; > = 0;


uniform float3 EFX_VL_Light3Position    < __UNIFORM_SLIDER_FLOAT3 ui_category = "Virtual Light 3"; ui_label = "Position"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "The light's base position as X/Y/Z coordinates. X/Y are NDC-like: in\nView/World Space (-1 = left/bottom, +1 = right/top in the\naspect-corrected view frustum, converted to true view space via the\nCamera Field of View tangent pair); in Screen Space X/Y map directly\nonto the display (X spans the full width, Y spans the full height TOP\nTO BOTTOM, so +1 = the BOTTOM edge and -1 = the TOP edge). Z is the\nnormalized depth plane (0 = at camera, 1 = far plane) in every space.\nAnimation and the world-anchor integration offset this base position\nat render time."; > = float3(0.4, -0.3, 0.4);

uniform float EFX_VL_Light3Scale        < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Scale"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip = "Global spatial multiplier on the light's footprint: scales the Light\nSize core radius, the Bloom halo radius and the falloff reach\ntogether. 1.0 (the default) keeps the calibrated sizes; 0.25 =\nquarter-size footprint; 4 = quadruple."; > = 1.0;

uniform float EFX_VL_Light3CameraResponse < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Camera Movement Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Scales this light's World Space anchor compensation. Requires Enable\nVirtual Lights on, this light enabled with nonzero Intensity,\nPositioning Space = World Space, and the Framework's Motion Vectors\nprovider enabled and publishing valid current-frame vectors. The\nresponse is applied once during anchor integration; the accumulated\noffset is consumed unscaled by the render pass. 0 follows the camera;\n1 fully follows the published motion."; > = 1.0;

uniform int EFX_VL_Light3LightHeader < ui_type = "radio"; ui_category = "Virtual Light 3"; ui_label = " "; ui_text = "\nVirtual Light 3 : Light Response"; ui_tooltip = "Section label, not a functional control. The settings below configure\nlight response."; > = 0;

uniform float  EFX_VL_Light3Intensity   < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Intensity"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.01; ui_tooltip = "Overall brightness of this light. 0 disables the light and skips its\nocclusion march; higher values increase its emitted contribution."; > = 0.0;

uniform float  EFX_VL_Light3Size        < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Light Size"; ui_min = 0.0; ui_max = 0.5; ui_step = 0.01; ui_tooltip = "The light's core radius (the tight disc around the source point), in\nfractions of the screen's larger dimension and scaled by the\nPositioning Scale. 0 (the default) keeps the default rendering (no\nhard core - the glow is the pure Bloom halo); 0.05 = a small sun-like\ndisc; 0.5 = a huge core."; > = 0.0;

uniform float  EFX_VL_Light3Softness    < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Softness"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "The light's edge softness (penumbra). 0 = hard edge; 1.0 = fully soft\ngradient. Controls the smoothstep transition at the glow's boundary\n(both the core disc and the bloom falloff)."; > = 0.5;

uniform float  EFX_VL_Light3Bloom       < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Bloom Radius"; ui_min = 0.0; ui_max = 0.5; ui_step = 0.01; ui_tooltip = "The light's bloom halo radius (the spatial extent of the wide\nscattered glow), in fractions of the screen's larger dimension and\nscaled by the Positioning Scale. The halo's ENERGY is the product of\nScattering Intensity and Glow Intensity (its spatial extent is this\nradius alone). 0 = point light (no halo); 0.15 (the default) = a\nmoderate halo; 0.5 = a wide diffuse glow."; > = 0.15;

uniform float  EFX_VL_Light3Luminescence< __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Luminescence"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "How much the light responds to scene brightness (the scene-brightness\nreactivity). At 0 the light is independent of scene brightness; at 1.0\nthe light's contribution is boosted where the scene is bright (the\nlight glows brighter against illuminated scene areas)."; > = 0.0;

uniform float  EFX_VL_Light3Attenuation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Distance Attenuation"; ui_min = 0.0; ui_max = 8.0; ui_step = 0.05; ui_tooltip = "The inverse falloff of the light over its view-space distance to the\nshading pixel: the contribution divides by (1 + distance x\nAttenuation). 0 (the default) disables the falloff entirely (uniform\nglow); higher values make the light fall off realistically with scene\ndistance, so nearby geometry receives most of the illumination."; > = 0.0;

uniform float  EFX_VL_Light3DepthPerception     < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Depth Perception"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "THIS light's depth-band attenuation (the Volumetric depth-perception\nprinciple): the light's contribution fades across pixels whose depth\nleaves the light's own Z plane, so a light resting on a background\nwall does not glow over foreground objects crossing it. 0 (the\ndefault) disables the band (depth-uniform glow); 1.0 applies the full\nattenuation across a 0.25 normalized-depth span."; > = 0.0;

uniform float  EFX_VL_Light3AmbientResponse     < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Ambient Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "How much the scene's overall ambient brightness lifts THIS light's\nbaseline intensity. At 0 the light is at its raw intensity; at 1.0 the\nlight receives up to double intensity in the brightest scene regions\n(the scene's ambient brightness amplifies the glow). This light's\nbrightness reactivity, distinct from its Luminescence slider."; > = 0.0;

uniform float  EFX_VL_Light3SurfaceResponse < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Surface Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "THIS light's surface interaction: re-weights the light's emission by\nthe reflectance of the surface it lands on (the pixel's own scene\ncolor, normalized by its brightest channel) - a red-lit wall keeps the\nred glow and absorbs the green/blue, a white surface returns the\nemission unchanged, so the light ILLUMINATES the scene's own palette\ninstead of painting over it (the refined light-surroundings\ninteraction). Energy-never-increasing: every factor lies in [0,1], so\nthe modulated glow can only be re-weighted toward the surface's\npalette, never amplified; genuinely black surfaces keep the emission\nunchanged (no false vanish). 0 (the default) keeps the pure additive\nglow (bit-identical); 1.0 is the fully albedo-modulated illumination.\nApplied as the final stage of this light's color chain, after the\natmospheric coloring."; > = 0.0;

uniform float  EFX_VL_Light3Glow < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Glow Intensity"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip = "THIS light's independent GLOW control: the energy multiplier on the\nbloom halo (the direct bloom read around the source), decoupled from\nthe volumetric in-scatter that Scattering Intensity also drives. The\nhalo's energy is the product of Scattering Intensity and this slider -\nthe atmospheric medium (Scattering above 0) must exist for the halo to\nexist, and Glow then shapes how brightly the direct bloom radiates\nthrough it: 1.0 gives the calibrated halo response; 0 (the default)\nremoves the direct bloom read while keeping the Light Size core and\nthe volumetric raymarched in-scatter; 2 doubles the halo against an\nunchanged in-scatter. Independent of Bloom Radius (the halo's spatial\nextent), Light Size (the source disc) and Intensity (the total\nemission scale)."; > = 0.0;

uniform float  EFX_VL_Light3Scattering          < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Scattering Intensity"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.01; ui_tooltip = "Strength of this light's scattered halo and volumetric in-scattering.\n0 disables scattered radiance; higher values increase the glow. The\nsource core is unaffected."; > = 0.0;

uniform float  EFX_VL_Light3BrightnessThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Brightness Threshold"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip = "THIS light's scene luminance threshold above which its luminescence\nresponse activates. Scene pixels brighter than this threshold drive\nthis light's Luminescence response (its contribution is boosted where\nthe scene is bright, creating the reactive glow). Each light resolves\nits own gate through the shared BrightnessGate core. 0.65 is the\nbalanced default."; > = 0.65;

uniform float  EFX_VL_Light3LuminanceResponse   < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Luminance Response"; ui_min = 0.0; ui_max = 3.0; ui_step = 0.01; ui_tooltip = "Scales this light scene-brightness response. 0 ignores scene\nluminance; 1.0 is unit response; 1.2 is the shared default, and higher\nvalues amplify the response."; > = 1.2;

uniform float  EFX_VL_Light3LightingContrast < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Lighting Contrast"; ui_min = 0.25; ui_max = 2.0; ui_step = 0.05; ui_tooltip = "Shapes THIS light's scene-driven response after its Brightness\nThreshold gate. Below 1 flattens the response; above 1 makes bright\nregions contribute more strongly and dim regions less. The light's\nbase emission and spatial falloff are unaffected. 1.0 preserves the\ncurrent lighting response."; > = 1.0;

uniform float  EFX_VL_Light3Anisotropy          < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Anisotropy"; ui_min = -0.85; ui_max = 0.85; ui_step = 0.01; ui_tooltip = "THIS light's Henyey-Greenstein phase function asymmetry, routed\nthrough the shared phase-response core (the same law the Volumetric\nFog and Dust consumers use). Positive values produce\nforward-scattering (the glow concentrates in the direction of bright\nscene content); negative values back-scatter; 0 (the default) is\nisotropic and costs nothing."; > = 0.0;

uniform int EFX_VL_Light3HighlightsHeader < ui_type = "radio"; ui_category = "Virtual Light 3"; ui_label = " "; ui_text = "\nVirtual Light 3 : Highlights"; ui_tooltip = "Section label, not a functional control. The settings below configure\nhighlights."; > = 0;

uniform float  EFX_VL_Light3Highlights      < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Highlights"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Creates HIGHLIGHTS on objects blocking THIS light's rays (the streaks\nthat wrap around an occluder's silhouette). The light sits at its\nscene position; scene objects occlude it and its glow passes AROUND\nthe occluder's silhouette as a halo. Highlights boosts this light's\nown resolved field at depth-discontinuity edges (occluder boundaries)\nso these around-the-object streaks create visible highlights on the\noccluding objects. INDEPENDENT of Intensity (which scales the emission\n- the two are orthogonal: Intensity controls how much light reaches\nthe screen; Highlights controls where, around occluders, that light\nconcentrates). SCENE-LUMINESCENCE LINKAGE: the highlight rides this\nlight's resolved luminance response - the same Brightness Threshold /\nLuminescence / Henyey-Greenstein chain that scales the light's own\ncontribution - so when the scene-luminescence system reports this\nlight contributes nothing (dark scene, luminance gate closed), the\nhighlight edge-boost vanishes with it, exactly like the Adaptive Lens\nShaft Highlights vanish when their flare sprite is invisible. 0 (the\ndefault) = no edge boost (the field is the diffuse glow unchanged);\n1.0 = the maximum edge boost (the around-object streaks dominate).\nOnly impacts this light's contribution - the other lights and every\nother system are unaffected."; > = 0.0;

uniform float  EFX_VL_Light3HighlightThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Highlight Threshold"; ui_min = 0.0; ui_max = 0.95; ui_step = 0.01; ui_tooltip = "Minimum brightness of THIS light's resolved field required for its\noccluder-edge highlight enhancement. Independent of Highlights (the\nboost intensity), the light's base Intensity and the scene Brightness\nThreshold (the separate luminescence gate). 0 disables threshold\nqualification and preserves the existing highlight result."; > = 0.0;

uniform float  EFX_VL_Light3HighlightSpread < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Highlight Spread"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Widens THIS light's highlight edge-detection kernel, extending the\nhighlight radius around the occluder's silhouette (a\nsub-surface-scattering-like outward bleed). 0 (the default) keeps the\n1-pixel cross kernel; 1.0 triples the kernel radius. Each light\nspreads independently - the kernel is fetched per light, only while\nthis light's Highlights slider is above 0."; > = 0.0;

uniform float  EFX_VL_Light3HighlightScattering < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Highlight Scattering"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Softens THIS light's highlight edges (an SSS-like diffusion): feathers\nthe highlight into the surrounding glow instead of the hard linear\nramp. 0 (the default) keeps the linear saturate(edgeMagnitude x 20)\nramp; higher values widen the smoothstep transition."; > = 0.0;

uniform float  EFX_VL_Light3HighlightThickness < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Highlight Thickness"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Dilates THIS light's highlight band outward from the occluder's\nsilhouette (the sub-surface-scatter band width): a second, wider\ndepth-edge cross is max'd into the detection, so the full-strength\nhighlight extends up to 3x farther around the occluder while the base\ncross keeps the crisp detection. Independent of Highlight Spread (the\ndetection reach) and Highlight Scattering (the ramp feather). 0 (the\ndefault) keeps the exact default band (bit-identical - the dilation\nfetches never execute); 1.0 is the widest band. Each light dilates\nindependently - the extra 4 depth fetches run per light, only while\nthis light's Highlights slider is above 0 and Thickness is above 0."; > = 0.0;

uniform float  EFX_VL_Light3HighlightOcclusion < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Highlight Occlusion"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Selects which side of the occluder's silhouette THIS light's highlight\nlands on (how the highlight interacts with the object's edge and the\nsurrounding environment). 0.5 (the default) keeps the default\nboth-sides band (bit-identical). 1.0 concentrates the highlight on the\noccluder's own rim - the sub-surface-scatter / rim-light read, the\nlight wrapping onto the object itself. 0.0 moves it to the background\nside of the silhouette - the bounced-light / light-wrap read, the\nlight collecting on the environment behind the occluder. Intermediate\nvalues blend continuously between the two models. Only active while\nthis light's Highlights slider is above 0."; > = 0.5;

uniform float  EFX_VL_Light3HighlightGloss < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Highlight Gloss"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "The energy concentration of THIS light's highlight: 0.5 (the default)\nis the neutral linear concentration (bit-identical); 1.0 tightens the\nconcentration into tight, glossy specular beads at the strongest depth\nedges (a bounded exponent of 4); 0.0 broadens it into a wide, diffuse\nbounce wash (an exponent of 0.25). Combine with Highlight Occlusion\n1.0 for the glossy specular rim read, or Occlusion 0.0 with Gloss 0\nfor the broad bounced-light wash. Only active while this light's\nHighlights slider is above 0."; > = 0.5;

uniform float  EFX_VL_Light3HighlightBloom < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Highlight Bloom"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "THIS light's highlight BLOOM lobe: a wide, soft secondary glow AROUND\nthe main highlight band, simulating the highlight's light bouncing off\nthe occluder's surface and illuminating its surroundings (bounced\nsurface lighting / light wrap). A far-ring depth probe (up to 5x the\ndetection radius) is shaped into a heavily feathered band at HALF the\nmain band's energy ceiling, landing on the same silhouette side as the\nHighlight Occlusion selection and fading with the same Highlight Depth\nBias / Depth Falloff suppression - the glow surrounds the highlight\nwithout ever outshining it. 0 (the default) keeps no bloom lobe\n(bit-identical - the far-ring fetches never execute); 1.0 is the\nwidest, brightest glow. Independent of Highlight Gloss (the main\nband's energy concentration) and Highlight Blur (the main band's\nspatial diffusion). Only active while this light's Highlights slider\nis above 0 - costs 4 extra depth fetches per pixel while engaged. Same\nkernel law as the Adaptive Lens Shaft Highlight Bloom."; > = 0.0;

uniform float  EFX_VL_Light3HighlightBlur < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Highlight Blur"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "THIS light's highlight BLUR: the main band's independent spatial\nsoftening - a diagonal ring (up to 3x the detection radius) is\naveraged with the axial edge response (the 8-neighbor isotropic mean),\nso the band diffuses like light scattered through a frosted medium\n(the sub-surface diffusion read): the peak softens and the extent\nwidens. Different from Highlight Scattering (the intensity-domain ramp\nfeather) and Highlight Thickness (the full-strength band dilation):\nBlur softens the band's spatial PROFILE, Scattering softens its\nintensity transition, Thickness extends it at full strength. 0 (the\ndefault) keeps the crisp axial detection (bit-identical - the diagonal\nfetches never execute); 1.0 is the fullest diffusion. Only active\nwhile this light's Highlights slider is above 0 - costs 4 extra depth\nfetches per pixel while engaged. Same kernel law as the Adaptive Lens\nShaft Highlight Blur."; > = 0.0;

uniform float  EFX_VL_Light3HighlightDepthBias < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Highlight Depth Bias"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "The depth where THIS light's highlight suppression begins (normalized\nlinearized depth): highlights ride at full strength up to this depth\nand fade beyond it. 0.0 (the default) starts the fade from the camera\nplane; higher values extend the full-strength highlight band deeper\ninto the scene before the fade begins."; > = 0.0;

uniform float  EFX_VL_Light3HighlightFalloff < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Highlight Depth Falloff"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip = "The span of THIS light's highlight fade, measured from the Highlight\nDepth Bias above: the suppression is a smoothstep from (bias) to (bias\n+ falloff), so the highlights fade to zero over exactly this depth\nspan. 1.0 (the default) completes the fade across the full remaining\ndepth range; smaller values concentrate the fade into a tight band\nright after the bias; larger values stretch the fade so highlights\nsurvive deeper."; > = 1.0;

uniform int EFX_VL_Light3ColorHeader < ui_type = "radio"; ui_category = "Virtual Light 3"; ui_label = " "; ui_text = "\nVirtual Light 3 : Color Response"; ui_tooltip = "Section label, not a functional control. The settings below configure\ncolor response."; > = 0;

uniform int EFX_VL_Light3ColorPreset < ui_category = "Virtual Light 3"; ui_label = "Color Preset"; ui_type = "combo"; ui_items = "Natural\0Chroma\0Chromaticity Luma\0Luminance Hue\0Source\0Custom"; ui_tooltip = "Natural, Chroma, Chromaticity Luma, Luminance Hue, Source, Custom.\nNatural is the default. The hybrid modes use this light's Color\ncontrol as the palette anchor."; > = 0;

uniform float3 EFX_VL_Light3Color       < ui_category = "Virtual Light 3"; ui_label = "Color"; ui_type = "color"; ui_tooltip = "The light's emitted color tint, in linear RGB (0-1 per channel).\nMultiplied with the Intensity and the glow falloff to produce the\nfinal emitted color. Used when this light's Color Preset is Custom;\nthe default matches this light's Natural preset, so Custom starts\nexactly where Natural is. Warm values like (1.0, 0.85, 0.6) give a\nsunlight-style glow, cool values like (0.6, 0.8, 1.0) give a moonlight\nor screen-glow tint, and saturated values produce neon-style accent\nlights."; > = float3(1.0, 0.6, 0.8);

uniform float  EFX_VL_Light3ColorAdaptation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Color Adaptation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "THIS light's chroma adaptation: progressively couples the light's\nemission color toward the scene's dominant light-source chromaticity\n(the shared 8-tap luminance-weighted ring estimate, fetched once per\npixel for all three lights), keeping the emission's own luminance -\nwarm scene light warms the glow, cool light cools it. Works on top of\nANY Color Preset (unlike the Chroma preset, which replaces the palette\noutright, adaptation blends it continuously), so the light keeps its\ntuned character while inheriting the environment's hue. 0 (the\ndefault) keeps the resolved emission unchanged; 1.0 fully adopts the\ndominant chroma. The shared estimate is fetched only while any light\ncarries an adaptation above 0."; > = 0.0;

uniform float  EFX_VL_Light3ColorScattering      < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Color Scattering"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "THIS light's luminance-preserving scattering tint: drives the light's\nemitted field brightness with the local scene luminance while keeping\nits chroma offsets - bright scene sources genuinely tint this light's\nglow around them (the Volumetric Fog scattering law, routed through\nthe shared ScatteringTint core). 0 keeps the pure emitted color; 0.5\n(the default) applies the default tint."; > = 0.0;

uniform float  EFX_VL_Light3AmbientColorResponse < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Ambient Color Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Blends THIS light's emitted field toward a bounded wide-radius ambient\nestimate of the environment (the shared AmbientColor core - a\nfixed-radius 9-tap pixel-isotropic ring around the pixel, fetched once\nper frame-pixel for all three lights): the light inherits the\nenvironment's chroma and illumination. 0 (the default) keeps the pure\nemitted color. Skipped entirely at 0 (the shared ring's 8 marginal\nfetches never execute while no light carries a response)."; > = 0.0;

uniform float EFX_VL_Light3AtmosphericTint < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Atmospheric Tint"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "THIS light's aerial-perspective color drift: progressively shifts its\nemitted color toward the shared atmospheric palette with depth,\nwithout changing its luminance. Independent of Atmospheric\nPerspective, which shapes the light's scattering intensity. 0 (the\ndefault) keeps the emitted color unchanged."; > = 0.0;

uniform float  EFX_VL_Light3Saturation           < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Saturation"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip = "Chroma shaping of THIS light's emitted field: 1.0 (the default) is\nexactly neutral; below 1.0 the light desaturates toward its own luma\n(cinematic aerial perspective); above 1.0 the chroma is exaggerated\nfor stylized atmospheres. Brightness stays constant (the luma pivot)."; > = 1.0;

uniform float  EFX_VL_Light3CAVisibility < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "CA Visibility"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "THIS light's additive chromatic-aberration enhancement, active while\nOverride Chromatic Aberration is enabled (the same per-feature CA\nVisibility pattern as the Adaptive Lens Sprite / Anamorphic / Vignette\nsliders). At 0 (the default) this light adds no extra fringe; the base\nfringe from the Chromatic Aberration group below still applies across\nthe lights' combined presence and is not gated by this slider. Above\n0, an ADDITIVE copy of the same centralized fringe is applied on top,\nscaled by this visibility and this light's own presence, so the\nper-light fringe lands only where THIS light actually contributes\n(fully bypassed at 0 - no extra fetch cost). The enhancement adds to\nthe base fringe - it never replaces or gates it, and the lights\nilluminate regardless of every CA setting."; > = 0.0;

uniform int EFX_VL_Light3AnimHeader < ui_type = "radio"; ui_category = "Virtual Light 3"; ui_label = " "; ui_text = "\nVirtual Light 3 : Animation"; ui_tooltip = "Section label, not a functional control. The settings below configure\nanimation."; > = 0;

uniform int    EFX_VL_Light3AnimMode    < ui_category = "Virtual Light 3"; ui_label = "Animation"; ui_type = "combo"; ui_items = "Static\0Orbit\0Drift\0Pulse\0Drift + Turbulence\0Drift + Gusts\0Drift + Turbulence + Gusts\0"; ui_tooltip = "Automated movement mode. Static = no movement; Orbit = the light\norbits around its base position (a circular sweep of radius 0.25 x\nMotion Strength in normalized screen space); Drift = the light drifts\nalong a smooth sinusoidal (Lissajous) path; Pulse = the light pulses\nin intensity (no position change); the three Drift combinations layer\nthe shared Turbulence and Gust envelopes (the Volumetric Dust motion\nmodel: turbulence displaces the path through value-noise flow, gusts\nsurge the intensity and push the drift direction in periodic wind\npulses)."; > = 0;

uniform float  EFX_VL_Light3AnimSpeed   < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Anim Speed"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip = "The animation speed multiplier for the selected movement mode (and the\nshared turbulence/gust envelopes)."; > = 0.3;

uniform float  EFX_VL_Light3AnimStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Virtual Light 3"; ui_label = "Motion Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Scales the amplitude of the selected movement mode (the orbit radius,\nthe drift reach, the turbulence displacement and the Pulse intensity\nmodulation alike - the pulse envelope rides this strength). 1.0 (the\ndefault) keeps the calibrated amplitudes; 0 collapses the movement AND\nthe pulse to a static, constant-intensity anchor."; > = 1.0;

uniform float EFX_VL_Light3Turbulence <
    __UNIFORM_SLIDER_FLOAT1
    ui_category = "Virtual Light 3";
    ui_label = "Turbulence";
    ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_tooltip = "THIS light's turbulence envelope (the Volumetric Dust motion model): a\nvalue-noise flow field displaces the animated light path, so the\nmovement reads as organic air response instead of a pure Lissajous\ncurve. Consumed by this light's Drift + Turbulence and Drift +\nTurbulence + Gusts animation modes; scaled by its Motion Strength.";
> = 0.35;

uniform float EFX_VL_Light3Gusts <
    __UNIFORM_SLIDER_FLOAT1
    ui_category = "Virtual Light 3";
    ui_label = "Gusts";
    ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_tooltip = "THIS light's gust envelope (the Volumetric Dust motion model):\nperiodic wind surges lift the light's intensity and push its drift\ndirection in believable pulses. Consumed by this light's Drift + Gusts\nand Drift + Turbulence + Gusts animation modes; scaled by its Motion\nStrength.";
> = 0.3;


// --- Virtual Light 3: Positioning ---


// --- Virtual Light 3: Lighting ---

// Shared lighting controls use the same order as Volumetric Fog and Dust.


// Per-light geometry, direct intensity, glow and depth-response extensions.


// Shared color-atmosphere controls use the same order as Volumetric Fog and Dust.


// Per-light optical and chromatic-aberration extensions.


// Per-light additive CA Visibility: it enhances the base fringe only
// where this light contributes and is fully bypassed at zero.


// Unique per-light shaft highlights: kept after all shared spatial,
// lighting, color-atmosphere and animation controls. Highlights defaults to zero.


// ===========================================================================
// 6. Ray Tracing (local override group: the occlusion implementations and
//    the shared ray/step contract)
// ===========================================================================
uniform bool EFX_VL_OverrideRT < ui_category = "Ray Tracing"; ui_category_toggle = 1; ui_label = "Override Ray Tracing"; ui_tooltip = "When enabled, this effect runs its own occlusion implementation\n(selected below) regardless of the global Enable Ray Tracing toggle in\n'EchelonFX | Framework'. The override IS the enable - there is no\nseparate local Enable Ray Tracing toggle.\nDisabled by default: the effect follows the framework's global Enable\nRay Tracing master switch (the deterministic Binary Occlusion Rays\nwhile that switch is off - the stable low-noise default).\nRay Length, Jitter Pattern are inherited from the framework's Ray\nTracing group while the override is off. Camera projection is resolved\nseparately in the Camera Projection group.\nPreset-stored per-effect values are kept and reapply the moment this\nis enabled.";  ui_category_closed = 1;> = false;
uniform int EFX_VL_RTImplementation < ui_category = "Ray Tracing"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "Binary Occlusion Rays\0Standard Ray Tracing (Light-Shaft Occlusion)\0Volumetric Raymarching\0"; ui_tooltip = "The per-light visibility estimator marched from the shading pixel\ntoward each light's screen anchor (the shared ray/step contract below\napplies to every implementation).\nBinary Occlusion Rays: the deterministic default march - each probe\ndepth-tests the scene against the ray's own depth, blockers snap fully\nlit/occluded, quality-scaled step counts (4/6/8/12). The stable\nlow-noise default.\nStandard Ray Tracing (Light-Shaft Occlusion): the local linear march\nunder the shared occluder-shell contract - the binary evidence keeps\nthe deep-blocker guarantee while thin occluders shade partially and\nshallow grazers occlude weakly instead of snapping.\nVolumetric Raymarching: the shared volumetric march taxonomy (stride\nschedule, Beer-Lambert transmittance, shell-screened collection) -\nbesides the visibility march, each unblocked probe collects the\nin-scattered scene light along the path, so the light's glow picks up\nthe scene it shines through (scaled by Scattering Intensity).\nOcclusion Density is consumed by Volumetric Raymarching only (the\nglow's Beer-Lambert optical depth); the two binary estimators are\nunaffected by it."; > = 0;
uniform float EFX_VL_RTRayLength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Ray Length"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip = "The occlusion march reach toward each light, as a multiplier of the\npixel-to-light distance: 1.0 (the default) marches the full path to\nthe light; 0.25 marches a quarter of the way (only the closest\nblockers register); above 1.0 the probes extend past the light so\noccluders farther along the view ray are detected while each probe\nstep becomes coarser."; > = 1.0;
uniform int EFX_VL_RTJitterPattern < ui_category = "Ray Tracing"; ui_label = "Jitter Pattern"; ui_type = "combo"; ui_items = "Off\0Interleaved Gradient\0Blue Noise\0"; ui_tooltip = "Off disables jitter and keeps the light occlusion probes at their\nunoffset deterministic positions. Interleaved Gradient selects the\nprocedural IGN phase and enables frame-to-frame golden-ratio rotation.\nBlue Noise selects the shared blue-noise phase and enables the same\nrotation. This effect has no temporal history of its own, so non-Off\nchoices can appear as per-frame shimmer unless a temporal stabilizer\nruns after it. Applies while Override Ray Tracing is enabled;\notherwise the Framework Jitter Pattern is inherited."; > = 0;
uniform int EFX_VL_RTAdvancedHeader < ui_type = "radio"; ui_category = "Ray Tracing"; ui_label = " "; ui_text = "\nRay Tracing: Advanced"; ui_tooltip = "Section label for the shared ray/step contract controls."; > = 0;
uniform float EFX_VL_RTStepLength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "March Step Length"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip = "Scales how the march distributes its probes over the ray length: 1.0\n(the default) spreads the quality-scaled step count evenly across the\nreach; values below 1.0 concentrate the probes near the receiver\n(coarse far field); values above 1.0 stretch the probes toward the\nlight (fine far field) - the same coverage law the shared march\ntaxonomy exposes."; > = 1.0;
uniform float EFX_VL_RTOcclusionBias < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Occlusion Shell Thickness"; ui_min = 0.0; ui_max = 0.1; ui_step = 0.002; ui_tooltip = "Occluder thickness of the shell-blocked implementations (Standard Ray\nTracing and Volumetric Raymarching), in normalized view depth: how far\nin front of a probe point the shared occluder-shell test still counts\na blocker partially, so thin occluders (fences, wires, foliage) shade\npartially and shallow grazers occlude weakly instead of snapping\nbetween fully lit and fully shadowed. 0 collapses the shell to the\nbinary test; 0.02 (the default) is the default shell."; > = 0.02;
uniform float EFX_VL_RTOcclusionDensity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Occlusion Density"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip = "The Beer-Lambert optical depth of the Volumetric Raymarching\nimplementation's glow absorption: the collected in-scatter is\nextinguished through this density along the marched path (higher\nvalues concentrate the glow near the light, lower values let the\ncollected scene light travel farther). 0 disables the absorption\n(uniform glow); 1.0 (the default) is the calibrated medium. The binary\nestimators (Binary Occlusion Rays, Standard Ray Tracing) do not\nconsume this control."; > = 1.0;

// ===========================================================================
// 7. Adaptive Sampling (local override group: the shared budget policy)
// ===========================================================================
uniform bool EFX_VL_OverrideAS < ui_category = "Adaptive Sampling"; ui_category_toggle = 1; ui_label = "Override Adaptive Sampling"; ui_tooltip = "When enabled, this effect uses its own Sampling Policy selection below\ninstead of the global setting published by the 'EchelonFX | Framework'\neffect's Adaptive Sampling group.\nDisabled by default: the effect follows the framework's global Enable\nAdaptive Sampling master switch (Fixed Quality while that switch is\noff).\nPreset-stored per-effect values are kept and reapply the moment this\nis enabled. The policy scales the occlusion march's step budget (every\nimplementation) and the volumetric raymarch's probe count.";  ui_category_closed = 1;> = false;
uniform int EFX_VL_SamplingPolicy < ui_category = "Adaptive Sampling"; ui_label = "Sampling Policy"; ui_type = "combo"; ui_items = "Fixed Quality\0Depth/Edge Adaptive\0Frame-Time Guard\0Hybrid Adaptive\0"; ui_tooltip = "The local default sampling policy for the occlusion marches. Fixed\nQuality keeps the quality ladder's budget; Depth/Edge Adaptive weights\nit by the local depth-edge complexity (the shared cross-Sobel the\nShaft Highlight system also builds on); Frame-Time Guard scales it by\nthe measured frame time against the target; Hybrid combines both.\nActive only while Override Adaptive Sampling is enabled."; > = 0;
uniform float EFX_VL_TargetFrameTimeMs < __UNIFORM_SLIDER_FLOAT1 ui_category = "Adaptive Sampling"; ui_label = "Target Frame Time (Ms)"; ui_min = 8.0; ui_max = 50.0; ui_step = 0.5; ui_tooltip = "The frame-time target of the Frame-Time Guard policy: when the\nmeasured frame time exceeds this target the march budgets scale down\ntoward the minimum budget ratio. This effect's LOCAL target applies\nwhile Override Adaptive Sampling is enabled; with the override off the\nframework's own global target (its Adaptive Sampling group) is\nconsumed instead, and this slider is inert."; > = 16.7;
uniform float EFX_VL_MinimumBudgetRatio < __UNIFORM_SLIDER_FLOAT1 ui_category = "Adaptive Sampling"; ui_label = "Minimum Sample Budget Ratio"; ui_min = 0.25; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "The floor of the frame-time-scaled budgets, as a ratio of the\nrequested count (the same shared floor the other adaptive-sampling\nconsumers apply). This effect's LOCAL floor applies while Override\nAdaptive Sampling is enabled; with the override off the framework's\nown global floor (its Adaptive Sampling group) is consumed instead,\nand this slider is inert."; > = 0.5;

// ===========================================================================
// 8. Blending (centralized EchelonFX blending + standardized local override)
// ===========================================================================
uniform bool  EFX_VL_OverrideBlend < ui_category = "Blending"; ui_category_toggle = 1; ui_label = "Override Blending Mode"; ui_tooltip = "When enabled, uses its own Blend Mode and Opacity, restricted to the\nareas or regions where the virtual lights are active (the light\npresence factor). Blending is implicitly active for this effect\nregardless of the framework's Blending settings. When disabled, the\nglobal full-screen settings from the EchelonFX Framework effect apply.";  ui_category_closed = 1;> = false;
uniform int   EFX_VL_Blend         < ui_category = "Blending"; ui_label = "Blend Mode"; ui_type = "combo"; ui_items = "Normal\0Add\0Screen\0Multiply\0Overlay\0Soft Light\0Hard Light\0Difference\0Lighten\0Darken\0Color Dodge\0Color Burn\0Exclusion\0Hue\0Saturation\0Color\0Luminosity\0Linear Burn\0Linear Dodge\0Vivid Light\0Linear Light\0Pin Light\0Hard Mix\0"; ui_tooltip = "Composite method for the virtual lights layer. Normal composites the\nlayer through the effect's own regional composition; Add through\nDarken are the classic per-channel blends; Color Dodge through Hard\nMix extend the set with the Photoshop-style separable equations and\nthe W3C non-separable Hue/Saturation/Color/Luminosity modes. No blend\nmode generates additional luminous energy - the virtual lights layer\nis a depth-driven modulation of the existing frame."; > = 0;
uniform float EFX_VL_Opacity       < __UNIFORM_SLIDER_FLOAT1 ui_category = "Blending"; ui_label = "Opacity"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Final mix between the game image and the composited virtual lights\nresult."; > = 1.0;

// ===========================================================================
// 9. Film Grain (centralized EchelonFX grain + standardized local override)
// ===========================================================================
uniform bool EFX_VL_OverrideGrain <
    ui_category = "Film Grain";
    ui_category_toggle = 1;
    ui_label = "Override Film Grain";
    ui_tooltip = "When enabled, this effect applies its own film grain (the settings\nbelow) restricted to the areas or regions where this effect is active,\nlayered on top of the framework's global full-screen grain pass. When\ndisabled, no local grain is applied here and the frame inherits the\nframework's global Film Grain settings.";
 ui_category_closed = 1;> = false;
uniform int EFX_VL_Grain <
    ui_category = "Film Grain";
    ui_label = "Implementation";
    ui_type = "combo";
    ui_items = "None\0Emulsion\0Digital Sensor\0Energy Conservative\0Rotated Perlin\0Gaussian Multiplicative\0Density Perlin\0Quantized Halide\0Simplex Gradient\0Correlated Grain\0";
    ui_tooltip = "LOCAL grain synthesis method, only active when Override Film Grain is\nenabled - the same grain family the framework's Film Grain\nImplementation routes to (Emulsion value-noise cells, Digital Sensor\ngaussians, Energy Conservative white noise, Rotated Perlin fields,\nGaussian Multiplicative gain, Density Perlin, Quantized Halide,\nSimplex Gradient).";
> = 0;
uniform float EFX_VL_GrainAmount < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Amount"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Film Grain Amount - only active when\nOverride Film Grain is enabled. Strength of the grain (0 bypasses\nbefore any noise evaluation)."; > = 0.0;
uniform float EFX_VL_GrainSize < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Size"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip = "LOCAL override of the framework's Film Grain Size - only active when\nOverride Film Grain is enabled. Grain cell size in pixels."; > = 1.0;
uniform float EFX_VL_GrainAnchor < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Anchor"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Grain Anchor - only active when\nOverride Film Grain is enabled. The luminance the grain response is\ncentered on."; > = 0.18;
uniform float EFX_VL_GrainShadowReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Shadow Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Grain Shadow Reach - only active\nwhen Override Film Grain is enabled. How far below the anchor the\ngrain response fades out."; > = 0.18;
uniform float EFX_VL_GrainHighlightReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Highlight Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Grain Highlight Reach - only active\nwhen Override Film Grain is enabled. How far above the anchor the\ngrain response fades out."; > = 0.5;
uniform float EFX_VL_GrainDecorrelation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Color Decorrelation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "LOCAL override of the framework's Grain Color Decorrelation - only\nactive when Override Film Grain is enabled. Mix between monochrome\ngrain and independent per-channel dye-layer grain."; > = 0.0;

// ===========================================================================
// 10. Depth Buffer (centralized EchelonFX depth system + local override)
// ===========================================================================
uniform bool  EFX_VL_OverrideDepth  < ui_category = "Depth Buffer"; ui_category_toggle = 1; ui_label = "Override Depth Buffer"; ui_tooltip = "When enabled, uses its own Depth Buffer settings, restricted to the\nareas or regions where the virtual lights are active. Depth is\nimplicitly active for this effect regardless of the framework's Depth\nDetection toggle. When disabled, the global full-screen settings from\nthe EchelonFX Framework effect apply.";  ui_category_closed = 1;> = false;
uniform int   EFX_VL_DepthLayer     < ui_category = "Depth Buffer"; ui_label = "Depth Range"; ui_type = "combo"; ui_items = "Full Screen\0Foreground\0Midground\0Background\0Midground + Background\0Custom Range\0"; ui_tooltip = "Limits where the virtual lights render, in ReShade normalized\nlinearized depth. Full Screen preserves full-frame behavior at zero\nextra gate cost; the named presets gate the lights to one depth band\nof the scene; Custom Range uses the two sliders below. Every virtual\nlights implementation fundamentally requires the depth buffer for its\nocclusion computation, so the depth fetch itself is not skipped in\nFull Screen - only the region gate's own sampling is."; > = 0;
uniform float EFX_VL_DepthNear      < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Near Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip = "Near culling point for the Custom Range preset, in normalized\nlinearized depth (0 = near plane). Ignored by the other presets."; > = 0.0;
uniform float EFX_VL_DepthFar       < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Far Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip = "Far culling point for the Custom Range preset, in normalized\nlinearized depth (1 = far plane / sky). Ignored by the other presets."; > = 1.0;
uniform float EFX_VL_DepthCull      < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Culling Softness"; ui_min = 0.0; ui_max = 0.25; ui_step = 0.005; ui_tooltip = "Width of the smooth transition at both culling points. 0 produces a\nhard step; larger values feather the near/far boundaries so the gate\nnever shows as a visible edge."; > = 0.02;

// ===========================================================================
// 11. Chromatic Aberration (the CA framework integration)
// ===========================================================================
uniform bool  EFX_VL_OverrideCA     < ui_category = "Chromatic Aberration"; ui_category_toggle = 1; ui_label = "Override Chromatic Aberration"; ui_tooltip = "When enabled, uses its own Chromatic Aberration settings, restricted\nto the areas or regions where the virtual lights are active (the light\npresence factor). CA is implicitly active for this effect (the local\nCA mode applies even if the framework's CA is None). When disabled,\nthe global full-screen settings from the EchelonFX Framework effect\napply.";  ui_category_closed = 1;> = false;
uniform int   EFX_VL_CA             < ui_category = "Chromatic Aberration"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "None\0RGB Shift\0Radial Zoom\0Spectral Dispersion\0Spectral Fringe\0Lens Profile\0"; ui_tooltip = "Lens-fringe style applied to the composited result, active only inside\nthis effect's affected region (the full display for full-screen\neffects). None costs nothing. RGB Shift translates the red/blue\nchannels radially, Radial Zoom scales them about the screen center,\nSpectral Fringe sweeps an 8-tap energy-normalized wavelength spread\nalong the radial direction, and Lens Profile applies the physical\nradial model (aspect-corrected, radius^power falloff, the red/blue\namplitudes fixed at 1.0 - the shared lens shape is a calibrated\nphysical constant, no lens-shape sliders remain). Spectral Dispersion\nsweeps a 7-wavelength prism-style dispersion (Cauchy-equation\nwavelength-dependent offset, shorter wavelengths bend more;\nCIE-palette RGB weighting, DC-normalized so flat fields reproduce\nexactly)."; > = 0;
uniform float EFX_VL_CAStrength     < __UNIFORM_SLIDER_FLOAT1 ui_category = "Chromatic Aberration"; ui_label = "CA Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Displacement magnitude of the selected chromatic-aberration style. 0\ndisables the fringing entirely."; > = 0.1;
uniform float EFX_VL_CASpread       < __UNIFORM_SLIDER_FLOAT1 ui_category = "Chromatic Aberration"; ui_label = "CA Spread"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip = "Local override for the framework's CA Spread (the spatial spread of\nthe chromatic-aberration fringe). 1.0 (the default) keeps each style's\ncalibrated displacement; higher values widen the fringe area; lower\nvalues tighten it. Applies only while 'Override Chromatic Aberration'\nis enabled; otherwise the framework global on control texel 9 is\ninherited."; > = 1.0;

// ===========================================================================
// 12. Debanding & Dithering (centralized EchelonFX DD + local override)
// ===========================================================================
uniform bool  EFX_VL_OverrideDD        < ui_category = "Debanding & Dithering"; ui_category_toggle = 1; ui_label = "Override Debanding & Dithering"; ui_tooltip = "When enabled, uses its own Debanding & Dithering settings, restricted\nto the areas or regions where the effect is active (the processed\noutput is blended only within the light-presence and depth\ncontribution region; when no lights are enabled, the override\nprocesses the pass-through frame full-screen). DD is implicitly active\nfor this effect (the local modes apply even if the framework's modes\nare Off). When disabled, the global full-screen settings from the\nEchelonFX Framework effect apply.";  ui_category_closed = 1;> = false;
uniform int   EFX_VL_DebandMode        < ui_category = "Debanding & Dithering"; ui_label = "Debanding System"; ui_type = "combo"; ui_items = "Off\0Standard\0Advanced\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Debanding system' selector,\napplied to this effect's composite output only while 'Override\nDebanding & Dithering' is enabled. Virtual lights gradients are\nbanding-prone, so the shared system applies here like on every\nintegrating effect. Off costs nothing; Standard runs one neighborhood\npass at the resolved sampling quality; Advanced runs two passes, the\nsecond at a doubled radius."; > = 0;
uniform float EFX_VL_DebandStrength    < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Debanding Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Per-effect counterpart of the framework's 'Debanding strength' slider.\nApplies only while 'Override Debanding & Dithering' is enabled."; > = 0.75;
uniform float EFX_VL_DebandThreshold   < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Banding Detection Threshold"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.05; ui_tooltip = "Per-effect counterpart of the framework's 'Banding detection\nthreshold' slider, in LSB units of the resolved output bit depth.\nApplies only while 'Override Debanding & Dithering' is enabled."; > = 1.0;
uniform int   EFX_VL_DebandSampling    < ui_category = "Debanding & Dithering"; ui_label = "Sampling Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Sampling quality' selector\nfor the debanding neighborhood. Global follows the shared quality\nlevel of the 'EchelonFX | Framework' effect. Applies only while\n'Override Debanding & Dithering' is enabled."; > = 4;
uniform int   EFX_VL_DitherMode        < ui_category = "Debanding & Dithering"; ui_label = "Dithering System"; ui_type = "combo"; ui_items = "Off\0Ordered\0Blue Noise\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Dithering system' selector,\napplied after debanding right before the quantizing output write.\nApplies only while 'Override Debanding & Dithering' is enabled."; > = 0;
uniform float EFX_VL_DitherStrength    < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Dithering Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Per-effect counterpart of the framework's 'Dithering strength' slider:\n1.0 is the classic full-scale dither (+/- 0.5 LSB of the resolved\noutput bit depth). Applies only while 'Override Debanding & Dithering'\nis enabled."; > = 1.0;
uniform int   EFX_VL_OutputBitDepth   < ui_category = "Debanding & Dithering"; ui_label = "Output Bit Depth"; ui_type = "combo"; ui_items = "Auto\06-bit\08-bit\010-bit\016-bit\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Output bit depth' selector:\nAuto resolves through ReShade's runtime macros. Applies only while\n'Override Debanding & Dithering' is enabled."; > = 0;

// ===========================================================================
// 13. Debug (centralized EchelonFX debug routing)
// ===========================================================================
uniform int EFX_VL_Debug <
    ui_category = "Debug";
    ui_label = "Debug View";
    ui_type = "combo";
    ui_items = "Normal\0Split Screen A/B\0Raw Effect\0Absolute Difference\0Signed Contribution\0Depth Buffer\0Light Field\0CA Fringe\0Brightness Gate\0Occlusion\0Banding Detection\0Debanding Contribution\0Dithering Signal\0";
    ui_tooltip = "Diagnostic views; 0-5 follow the shared EchelonFX debug contract\n(Normal, Split Screen A/B against the framework-captured pristine\nframe, Raw Effect, Absolute Difference, Signed Contribution and the\nDepth Buffer layer view). Views 6-9 are this effect's diagnostics: 6\nLight Field = the virtual lights' raw illumination field (amplified\nfor visibility, pre-blend), 7 CA Fringe = the chromatic aberration\ndelta (the per-channel displacement applied this frame), 8 Brightness\nGate = the first enabled light's scene-brightness response gate (each\nlight resolves its own from its own Brightness Threshold) and 9\nOcclusion = the first enabled light's visibility resolution (1 = fully\nvisible, 0 = fully occluded). Views 10-12 show the shared Debanding &\nDithering diagnostics: 10 Banding Detection (green acceptance evidence\nof the debanding neighborhood over a dimmed image), 11 Debanding\nContribution (signed processed-minus-composite x4) and 12 Dithering\nSignal (the bounded dither offset x8 at the resolved bit depth and\nstrength). Debug views never modify settings or the non-debug\nrendering path.";
 ui_category_closed = 1;> = 0;

// ===========================================================================
// Hidden source uniforms (the suite-wide frame-sources contract: each effect
// declares its own hidden source uniforms - ReShade merges nothing;
// bufready_depth is silently dropped on ReShade 5.0+, so EFX_VL_DepthAvailable
// is only the 4.x framework-off fallback - the live depth-presence verdict
// comes from the framework control texture).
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
    if (animMode == 0 || animSpeed <= 0.0)
        return;
    const float amp = saturate(animStrength);
    const float t = timeSeconds * animSpeed;
    bool driftMode = (animMode == 2 || animMode == 4 || animMode == 5 || animMode == 6);
    if (animMode == 1) // Orbit
    {
        // Orbit the light around its OWN base position (the documented
        // behavior): a circular sweep of radius 0.25 x Motion Strength in
        // normalized screen space, so each light circles its own anchor.
        const float angle = t * 3.14159 * 0.4;
        const float orbitRadius = 0.25 * amp;
        outPosition.x = basePosition.x + cos(angle) * orbitRadius;
        outPosition.y = basePosition.y + sin(angle) * orbitRadius;
    }
    if (driftMode) // Drift (also the base of the combination modes)
    {
        const float2 drift = float2(sin(t * 0.7) * 0.3, cos(t * 0.5) * 0.3) * amp;
        outPosition.xy += drift;
    }
    if (animMode == 4 || animMode == 6) // Turbulence layer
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
    if (animMode == 5 || animMode == 6) // Gust layer
    {
        // The shared gust envelope (the Volumetric Dust gust taxonomy): a
        // periodic surge lifts the intensity and pushes the drift direction.
        const float gustEnv = 0.5 + 0.5 * sin(t * 0.9 + seed * 6.2831);
        const float surge = saturate(gustEnv * gustEnv * gustEnv) * saturate(gusts) * amp;
        outIntensity = baseIntensity * (1.0 + surge * 0.6);
        outPosition.xy += float2(sin(t * 0.7), cos(t * 0.5)) * surge * 0.15;
    }
    if (animMode == 3) // Pulse (intensity only, no position change)
    {
        const float pulse = 0.5 + 0.5 * sin(t * 3.14159 * 0.8);
        outIntensity = baseIntensity * lerp(1.0, lerp(0.4, 1.3, pulse), amp);
    }
}

// ===========================================================================
// Helper: resolve a light's screen anchor from its position space
// (the three-space mapping routes through the suite's centralized Positioning
// Space component - EFX_Spatial_ScreenAnchor in Core/EchelonFX_RayTracing.fxh
// owns the View/World/Screen semantics every discrete positioner in the suite
// publishes; the world-anchored offset rides additively on the shared
// mapping, exactly like the accumulated EFX_Spatial_IntegrateAnchor state
// the anchor pre-pass integrates below)
// ===========================================================================
float2 EFX_VL_LightAnchor(int space, float3 basePos, float2 anchorOffset,
                          float tanV, float tanH)
{
    // The centralized three-space mapping (Screen Space maps X/Y directly
    // onto the display; View/World Space reconstructs through the
    // aspect-corrected view frustum), with the light's own world-anchor
    // offset riding additively (0 for the non-world spaces - the caller
    // gates the offset - so the mapping stays bit-identical in every space).
    return EFX_Spatial_ScreenAnchor(space, basePos, tanV, tanH) + anchorOffset;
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
    if (dist < 0.001 || rayLength <= 0.0 || steps <= 0)
        return 1.0;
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
    [loop] for (int s = 1; s <= steps; ++s)
    {
        // The step's sample fraction inside its stride: the midpoint offset
        // by the jitter phase, clamped into the stride (the shared march
        // taxonomy; jitterPhase 0 reproduces the shipped exact form). The
        // March Step Length exponent re-distributes the probes (1.0 keeps the
        // even spread bit-identically; below 1 pulls them toward the receiver,
        // above 1 stretches them toward the light).
        const float tmLinear = min(max((float)s * stepSpan - jitterPhase * stepSpan * 0.9, (float)(s - 1) * stepSpan), (float)s * stepSpan);
        const float tm = (stepScale != 1.0) ? pow(max(tmLinear, EFX_EPSILON), rcp(max(stepScale, 0.05))) : tmLinear;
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
                // The shell-blocked estimators: the binary evidence keeps the
                // deep-blocker guarantee (a blocker far in front of the ray
                // point fully occludes) while the shared EFX_RT_ShellBlocker
                // contract adds partial transmittance for thin occluders and
                // shallow grazers inside the shell band.
                const float shell = EFX_RT_ShellBlocker(samplePos.z, sceneDepth, thickness);
                blocked = binary ? 1.0 : shell;
            }
            blockedSum += blocked;
            if (impl == 2 && blocked < 1.0)
            {
                // The step's Beer-Lambert share of the ray's optical depth
                // (exp(-x) == exp2(-x * log2(e)) inlined), with the shell-
                // screened in-scattered scene-light collection (the shared
                // PT methodology: unblocked steps gather the scene the light
                // shines through; the medium's absorption rides only the
                // unblocked steps, exactly like the shared march core).

                // no consumer: the visibility estimator returns the blocked
                // fraction and the glow uses the per-step share directly -
                // the dead multiply per unblocked step is removed.)
                const float stepT = exp2(-(opticalDepth * stepSpan) * 1.442695);
                glow += EFX_SampleColor(sampleUV).rgb * (1.0 - blocked) * stepT * stepSpan;
            }
        }
    }
    return saturate(1.0 - blockedSum * rcp(stepCountF));
}

// ===========================================================================
// Helper: one virtual light's contribution at a pixel (the shared
// implementation consumed identically by all three lights)
// ===========================================================================
struct EFX_VL_LightResult
{
    float3 field;      // the colored illumination contribution
    float  presence;   // the composite weight (fringe/grain/DD scoping)
    float  visibility; // the occlusion resolution (debug view 9)
    float3 glow;       // the volumetric in-scatter term (implementation 2)
};

EFX_VL_LightResult EFX_VL_EvaluateLight(
    bool enable, int space, float3 basePos, float2 anchorOffset,
    float3 color, float intensity, float size, float bloom, float scale,
    float softness, float luminescence, float attenuation,
    float brightThreshold, float lightingContrast, float luminanceResponse, float ambientResponse,
    float scattering, float glow, float anisotropy, float depthPerception,
    float highlights, float highlightThreshold, float highlightSpread, float highlightScattering,
    float highlightThickness, float highlightOcclusion, float highlightGloss,
    float highlightBloom, float highlightBlur,
    float highlightDepthBias, float highlightFalloff,
    int animMode, float animSpeed, float animStrength,
    float2 uv, float3 pixelPos, float pixelDepth,
    float tanV, float tanH,
    int impl, int steps, float rayLength, float stepScale, float jitterPhase,
    float thickness, float opticalDepth, float atmosphericPerspective,
    float sceneLuma, float timeSeconds, float turbulence, float gusts, float seed,
    float colorAdaptation, float colorScattering, float ambientColorResponse,
    float atmosphericTint, float saturation, float surfaceResponse,
    float3 sceneColor, float3 dominantChroma,
    float3 envChroma, float envLuma, bool envValid,
    bool occlusionDebugKeepAlive)
{
    EFX_VL_LightResult r;
    r.field = 0.0.xxx;
    r.presence = 0.0;
    r.visibility = 1.0;
    r.glow = 0.0.xxx;
    if (!enable || intensity <= 0.0)
        return r;

    // Animation (orbit / drift / pulse / turbulence / gusts).
    float3 animPos; float animInt;
    EFX_VL_AnimateLight(animMode, animSpeed, animStrength, basePos, intensity,
                        timeSeconds, turbulence, gusts, seed, animPos, animInt);
    if (animInt <= 0.0)
        return r;

    // The screen anchor (the world-anchor offset only shifts the anchor while
    // the light is world-anchored; the offset already carries the response
    // scaling from the integration pass, so it is consumed unscaled here -
    // scaling it again would square the response and make the slider jump
    // the light whenever it changes).
    const float2 anchorUV = EFX_VL_LightAnchor(space, animPos,
                                               (space == 1) ? anchorOffset : 0.0.xx,
                                               tanV, tanH);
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
    if (attenuation > 0.0)
    {
        const float viewDist = length(lightPos - pixelPos);
        falloff = 1.0 / (1.0 + viewDist * max(attenuation, 0.0));
    }

    // Depth perception: the shared depth-band attenuation around the light's
    // own depth plane (0 keeps the default depth-uniform glow).
    float depthBand = 1.0;
    if (depthPerception > 0.0)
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
    if (atmosphericPerspective > 0.0)
        atmosFade = lerp(1.0, saturate(lz), saturate(atmosphericPerspective));

    // Occlusion: the unified march toward the light anchor. The march folds
    // out where the light's spatial footprint is provably negligible. The
    // halo is a Gaussian tail that never reaches exactly zero in float, so

    // 1e-4 floor bounds the discarded contribution to 0.01% of the light's
    // emission (far below one 8-bit step) while removing the up-to-steps
    // depth fetches + view-space projections for the large majority of
    // pixels outside the core/bloom footprint. The occlusion diagnostic
    // view keeps its per-light readout truthful everywhere (the debug-9
    // keep-alive exemption).
    float3 marchGlow = 0.0.xxx;
    float occ = 1.0;
    // The debug-9 keep-alive exemption consumes the caller's RESOLVED debug
    // view (EFX_VL_Pixel resolves the framework-global override and applies
    // the screenshot guard before calling): the raw-uniform form kept the
    // per-light marches running with no diagnostic consumer whenever a
    // framework-global diagnostic was selected while the local selector sat
    // elsewhere (the occlusion readout it feeds is shown by view 9 alone).
    if (rayLength > 0.0 && steps > 0 && (spatial > 1.0e-4 || occlusionDebugKeepAlive))
        occ = EFX_VL_OcclusionMarch(pixelPos, lightPos, rayLength, tanV, tanH,
                                    impl, steps, stepScale, jitterPhase, thickness,
                                    opticalDepth, marchGlow);
    r.visibility = occ;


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
    const float lightGate = EFX_VCore_ContrastResponse(EFX_VCore_BrightnessGate(sceneLuma, brightThreshold), lightingContrast);
    const float ambientBoost = 1.0 + lightGate * saturate(ambientResponse) * saturate(luminanceResponse);
    float lumResponse = lerp(1.0, lightGate, saturate(luminescence));
    lumResponse = EFX_VCore_HGLightResponse(sceneLuma, lumResponse, anisotropy);

    const float weight = saturate(animInt * spatial * occ * lumResponse * ambientBoost * falloff * depthBand * atmosFade);
    r.presence = weight;
    // The halo carries the in-scattered glow energy: Scattering Intensity
    // (the atmospheric medium's response, which also scales the volumetric
    // in-scatter below) times the light's independent Glow multiplier (the
    // direct bloom read, decoupled from the volumetric in-scatter); at the
    // default Glow 1.0 the rendered footprint equals the calibrated one
    // bit-identically (the product collapses to exactly Scattering). The
    // Light Size core is unaffected - it models the source disc.
    const float spatialGlow = max(coreMask, haloSoft * max(scattering, 0.0) * max(glow, 0.0));
    r.field = color * weight * spatialGlow * rcp(max(spatial, EFX_EPSILON));
    // The volumetric implementation's collected scene light (the in-scatter
    // along the receiver-to-light path), scaled by the light's own presence
    // and its own scattering intensity.
    if (impl == 2)
        r.glow = marchGlow * weight * max(scattering, 0.0) * 0.5;

    // --- Per-light Shaft Highlights (the consolidated shared core; refined
    //     with the independent Thickness / Occlusion / Gloss / Bloom / Blur
    //     shaping)
    // Each light boosts its OWN emission at depth-discontinuity edges through
    // the shared EFX_Highlight_ family (Core/EchelonFX_Common.fxh) - the same
    // implementation Adaptive Lens' Shaft Highlights route through - shaped by
    // this light's own Highlights / Spread / Thickness / Scattering / Occlusion
    // / Gloss / Bloom / Blur / Depth Bias / Falloff controls. The
    // SCENE-LUMINESCENCE LINKAGE: the boost's responseGate is this light's
    // resolved luminance response (saturate(lumResponse)) - the same Brightness
    // Gate -> Luminescence -> HG phase chain that scales the contribution
    // weight above - so when the scene-luminescence system reports this light
    // contributes nothing (dark scene, luminance gate closed), the edge-boost
    // vanishes with the light itself, exactly like the Adaptive Lens highlights
    // vanish when their flare sprite is invisible. The factor multiplies the
    // light's total emission (field + volumetric in-scatter); at Highlights 0
    // (the default) the shared factor returns exactly 1.0 and the depth fetch
    // folds into this uniform-coherent gate (zero cost).
    if (highlights > 0.0 && r.presence > 0.0)
    {
        // Blur (the band's spatial diffusion) and Bloom (the far-ring probe
        // for the secondary glow lobe) ride their own per-light controls;
        // both default 0, so their fetches never execute at the neutral
        // configuration (bit-identical).
        const EFX_Highlight_EdgeSample highlightEdge =
            EFX_Highlight_SampleEdge(uv, pixelDepth, highlightSpread, highlightThickness,
                                     highlightBlur, highlightBloom);
        const float highlightBoost = EFX_Highlight_BoostFactor(
            highlightEdge.magnitude, EFX_Luma(r.field + r.glow), highlights,
            highlightScattering, highlightDepthBias, highlightFalloff,
            pixelDepth, saturate(lumResponse), 1.0,
            highlightEdge.occluderSide, highlightOcclusion, highlightGloss,
            highlightEdge.bloomMagnitude, highlightBloom, highlightThreshold);
        r.field *= highlightBoost;
        r.glow  *= highlightBoost;
    }

    // --- THIS light's atmospheric coloring (the Volumetric Fog / Dust
    //     color-post-process laws, sourced from the suite's shared core
    //     color systems) ---
    // Applied to THIS light's own emission (the resolved field plus its
    // volumetric in-scatter) in the shared color-chain order: the chroma
    // adaptation first (the palette coupling to the scene's dominant light
    // chromaticity), then the ambient environmental coloration, then the
    // luminance-preserving scattering tint, then the chroma shaping, and
    // finally the surface response (the albedo-modulated illumination - the
    // light re-weighted by the surface it lands on). The environment
    // estimates themselves are fetched ONCE per pixel in the main pass (the
    // shared EFX_VCore_AmbientColor ring and the shared EFX_VCore_
    // DominantChroma ring) and ride in here, so three per-light blends cost
    // the shared gathers; while no light carries a response the gathers are
    // skipped entirely in the main pass. At the neutral defaults (Color
    // Adaptation 0, Ambient Color Response 0, Color Scattering 0.5,
    // Saturation 1.0, Surface Response 0) only the tint stage applies, as
    // the shared chain does at its defaults (bit-identical).
    float3 emission = r.field + r.glow;
    if (colorAdaptation > 0.0)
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
    if (atmosphericTint > 0.0)
        emission = EFX_VCore_AtmosphericTint(emission, pixelDepth, atmosphericTint);
    if (colorScattering > 0.0)
        emission = EFX_VCore_ScatteringTint(emission, sceneLuma, colorScattering);
    if (saturation != 1.0)
    {
        // The chroma shaping (max instead of saturate: the slider spans
        // [0, 2] and values above 1 exaggerate the resolved chroma).
        emission = lerp(dot(emission, 0.333.xxx).xxx, emission, max(saturation, 0.0));
    }
    if (surfaceResponse > 0.0)
    {
        // The surface interaction (the shared EFX_VCore_SurfaceTint law):
        // the emission re-weighted by the surface's own reflectance, so the
        // light illuminates the scene's palette instead of painting over it.
        emission = EFX_VCore_SurfaceTint(emission, sceneColor, surfaceResponse);
    }
    r.field = emission;
    r.glow = 0.0.xxx;
    return r;
}

// ===========================================================================
// World-anchor integration pre-pass (one texel per light)
// ===========================================================================
// Resolve one aspect-correct camera projection for positioning and ray reconstruction.
// The Framework publishes a vertical FOV; the local axis selector is used
// only for Custom or when the Framework is inactive.
void EFX_VL_CameraTangentPair(bool frameworkActive, float frameworkFov,
                            out float tanV, out float tanH)
{
    const bool inheritFrameworkFov = frameworkActive && (EFX_VL_FOVSource == 0);
    const float cameraFov = inheritFrameworkFov ? frameworkFov : EFX_VL_FieldOfView;
    EFX_RT_TangentPair(cameraFov, tanV, tanH);
    if (!inheritFrameworkFov && EFX_VL_FieldOfViewAxis == 1)
    {
        const float aspect = (float)BUFFER_WIDTH / (float)BUFFER_HEIGHT;
        tanH = tan(radians(clamp(EFX_VL_FieldOfView, 30.0, 120.0)) * 0.5);
        tanV = tanH * rcp(aspect);
    }
}

float4 EFX_VL_AnchorPS(float4 pos : SV_Position) : SV_Target
{
    const int idx = (int)floor(pos.x);
    const float4 old = tex2Dlod(EFX_VL_AnchorHistSampler,
                                float4(((float)idx + 0.5) / 3.0, 0.5, 0.0, 0.0));
    // Resolve each slot's state (the three lights' enable/space/response are
    // distinct uniforms, so the selection is explicit).
    bool  enabled; int space; float3 basePos; float response;
    if (idx == 0) { enabled = EFX_VL_Light1Enable; space = EFX_VL_Light1Space; basePos = EFX_VL_Light1Position; response = EFX_VL_Light1CameraResponse; }
    else if (idx == 1) { enabled = EFX_VL_Light2Enable; space = EFX_VL_Light2Space; basePos = EFX_VL_Light2Position; response = EFX_VL_Light2CameraResponse; }
    else { enabled = EFX_VL_Light3Enable; space = EFX_VL_Light3Space; basePos = EFX_VL_Light3Position; response = EFX_VL_Light3CameraResponse; }
    // Non-world anchors (and disabled lights) snap to zero: the accumulator
    // never carries stale offsets across space switches.
    if (!EFX_VL_Enable || !enabled || space != 1)
        return float4(0.0, 0.0, 0.0, 1.0);
    // The framework's resolved camera FOV (the same resolution the main pass
    // applies; the local override and the framework global route identically).
    // The verdict is the freshness-aware canonical form: the texel 0 magic
    // alone persists after the framework technique is disabled, so the
    // magic-only form kept integrating the anchors against the stale
    // published FOV instead of reverting to the local override.
    float4 fw0 = EFX_Kernel_Texel(0);
    float4 fw7 = EFX_Kernel_Texel(7);
    const bool fwActive = EFX_Kernel_FrameworkActive(fw0, EFX_VL_FrameCount);
    float tanV, tanH;
    EFX_VL_CameraTangentPair(fwActive, fw7.z, tanV, tanH);
    // The current integrated anchor (base + accumulated offset).
    const float lz = max(basePos.z, 0.01);
    const float3 baseView = float3(basePos.x * tanH * lz, basePos.y * tanV * lz, lz);
    const float2 anchorUV = EFX_ClampUV(EFX_RT_ViewToUV(baseView, tanV, tanH) + old.xy);
    // Integrate the published camera-motion field (motion.rg points to the
    // previous-frame source location, so the content's per-frame shift is
    // -rg; the world-anchored light follows it, scaled by the response).
    // The bounded accumulator step routes through the suite's centralized
    // EFX_Spatial_IntegrateAnchor component in Core/EchelonFX_RayTracing.fxh
    // (the same bounded step every texture-integrated World Space anchor in
    // the suite consumes: counter-shift by the sampled vector, the response
    // applied once at integration time, the +-2 clamp - bit-identical to the

    const float4 motion = EFX_Motion_Sample(anchorUV);
    // Canonical two-part motion trust verdict (the shared contract form):
    // EFX_Motion_IsValid alone reads the vector's flag, which persists in the
    // motion texture after the provider stops publishing - the anchor then
    // kept counter-shifting by the same stale vector every frame until it
    // pinned at the clamp. The publication freshness check rejects that.
    const bool motionTrusted = EFX_Motion_Published(EFX_VL_FrameCount) && EFX_Motion_IsValid(motion);
    const float2 acc = EFX_Spatial_IntegrateAnchor(old.xy, motion.rg,
                                                   motionTrusted,
                                                   response);
    return float4(acc, 0.0, 1.0);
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
float4 EFX_VL_Pixel(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float4 src = EFX_SampleColor(uv);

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
    // Screenshot guard (the shared EFX_DebugOutput contract applied to this
    // effect's own early-return diagnostic paths): while ReShade captures a
    // screenshot, every diagnostic view (2 and above) collapses to Normal for
    // this frame, so no diagnostic can leak into a screenshot through the
    // effect-specific early returns or the shared DD previews. The fetch
    // runs only while a diagnostic view is selected (the composite path pays
    // nothing); with the framework inactive the guard is inert. The fetched
    // texel is hoisted into fw9 and reused by the adaptive-budget resolution

    // and EFX_DebugOutput's internal guard) fetched the same 1x1 control
    // texel up to three times per pixel through differently-written
    // expressions.
    float4 fw9 = (debugMode >= 2 && EFX_FWActive) ? EFX_Kernel_Texel(9) : float4(1.0, 0.0, 0.5, 0.0);
    if (debugMode >= 2 && EFX_FWActive && fw9.w > 0.5)
        debugMode = 0;

    // Pooled control-texel fetches: texels 4/5 (the global Debanding &
    // Dithering pair) and texels 10/11 (the global Film Grain pair) are
    // consumed only by their override paths - EFX_Kernel_FilmGrainDelta
    // returns exactly 0.0.xxx while Override Film Grain is off (or a
    // diagnostic view is selected) and the DD stage only runs while Override
    // DD is enabled or a shared DD diagnostic view is selected - so their
    // fetches fold into those conditions (bit-identical: the states the
    // skipped fetches would have resolved are never consumed).
    const bool ddNeeded = EFX_VL_OverrideDD || (debugMode >= 10 && debugMode <= 12);
    const bool grainNeeded = EFX_VL_OverrideGrain && debugMode < 6;
    float4 EFX_FW4 = ddNeeded ? EFX_Kernel_Texel(4) : float4(0.0, 0.0, 0.0, 0.0);
    float4 EFX_FW5 = ddNeeded ? EFX_Kernel_Texel(5) : float4(0.0, 0.0, 0.0, 0.0);
    float4 EFX_FW10 = grainNeeded ? EFX_Kernel_Texel(10) : float4(0.0, 0.0, 0.0, 0.0);
    float4 EFX_FW11 = grainNeeded ? EFX_Kernel_Texel(11) : float4(0.0, 0.0, 0.0, 0.0);
    const EFX_GrainState grainState = EFX_Kernel_GrainState(EFX_VL_OverrideGrain, EFX_VL_Grain, EFX_VL_GrainAmount, EFX_VL_GrainSize,
                                                            EFX_VL_GrainAnchor, EFX_VL_GrainShadowReach, EFX_VL_GrainHighlightReach,
                                                            EFX_VL_GrainDecorrelation, EFX_FWActive, EFX_FW10, EFX_FW11);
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
    const float3 caLens     = (caMode == 5 && EFX_FWActive) ? EFX_Kernel_Texel(3).yzw : EFX_KERNEL_CA_LENS;
    const float caSpread    = saturate(EFX_VL_CASpread);
    // (There is no global CA Visibility gate anymore - replaced it
    // with the per-light CA Visibility controls in the Color subgroups, applied
    // as an ADDITIVE enhancement tier in the fringe computation below. The
    // sole master gate for the whole effect is EFX_VL_Enable (combined with
    // any-light-enabled).)
    const bool effectActive = EFX_VL_Enable
        && (EFX_VL_Light1Enable || EFX_VL_Light2Enable || EFX_VL_Light3Enable);

    if (!effectActive)
    {
        if (debugMode >= 6 && debugMode <= 9)
            return float4(0.0.xxx, 1.0);
        // Inactive-effect bypass: the composite of the source with itself at
        // region 0 is exactly the source (bit-identical), so the pass-through
        // skips the blend evaluation entirely (with a non-Normal framework
        // blend mode the full EFX_Blend - including the expensive W3C
        // non-separable modes - would otherwise be evaluated and discarded).
        float4 finalOff = src;
        // Inactive-effect bypass: with Override Debanding & Dithering enabled
        // the local systems apply across this effect's (pass-through) output;
        // with the override OFF the effect inherits the framework's full-screen
        // DebandDither pass - it has already covered the frame exactly once
        // before any EchelonFX effect runs, so the composite passes through
        // untouched here and only the shared diagnostic views 10-12 keep their
        // on-demand preview (the shared settings are never applied a second time).
        if (EFX_VL_OverrideDD || (debugMode >= 10 && debugMode <= 12))
            finalOff = EFX_Kernel_DebandDitherScoped(finalOff, uv, pos.xy, ddState, debugMode, 10, 1.0);
        return EFX_DebugOutput(src, src, finalOff, debugMode, 0.0.xxx, uv, EFX_FWActive,
                               depthState.layer, depthState.nearBound, depthState.farBound,
                               depthState.cull, depthState.usable);
    }

    const float depth = EFX_SampleDepth(uv);
    // Unusable-depth early-out (the shared suite convention): with a
    // degenerate/constant depth plane the occlusion march's binary test
    // collapses (lights would flicker or vanish) while the full march cost is
    // still paid - so the frame passes through untouched with the magenta
    // depth diagnostic and the effect-specific views report their truthful
    // zero signal.
    if (!depthState.usable)
    {
        if (debugMode >= 6 && debugMode <= 9)
            return float4(0.0.xxx, 1.0);
        return EFX_DebugOutput(src, src, src, debugMode, float3(1.0, 0.0, 1.0), uv, EFX_FWActive,
                               depthState.layer, depthState.nearBound, depthState.farBound,
                               depthState.cull, depthState.usable);
}
    // The ray/step contract: the local override routes the implementation's
    // own uniforms; otherwise the framework's shared Ray Tracing values apply
    // and the framework's global Enable Ray Tracing master switch governs the
    // estimator's enable state (the override IS the enable when on).
    float4 EFX_FW7RT = EFX_Kernel_Texel(7);
    float4 EFX_FW8RT = EFX_Kernel_Texel(8);
    const EFX_RTGlobalState rtState = EFX_Kernel_RTState(EFX_VL_OverrideRT, EFX_FWActive, EFX_FW7RT, EFX_FW8RT,
                                                         EFX_VL_RTRayLength,
                                                         EFX_VL_FieldOfView, EFX_VL_RTJitterPattern);
    // Adaptive Sampling resolution (the shared override contract): texel
    // 6.y carries the framework's global Adaptive Sampling master switch,
    // texel 6.z the global policy. Without the local override a framework
    // switch that is off resolves the policy to Fixed Quality (0); with the
    // override the local combo index maps onto the shared policy codes.
    float4 EFX_FW6AS = EFX_Kernel_Texel(6);
    float4 EFX_FW9AS = 0.0.xxxx;
    // The shared minimum-budget ratio is read only when the global policy can
    // consume it: the local override is off, the framework master switch is
    // on, and the global policy is Frame-Time Guard or Hybrid Adaptive.
    if (!EFX_VL_OverrideAS && EFX_FWActive && EFX_FW6AS.y > 0.5 && EFX_FW6AS.z >= 2.0)
        EFX_FW9AS = EFX_Kernel_Texel(9);
    const EFX_AdaptiveSamplingState adaptiveState = EFX_Kernel_AdaptiveSamplingState(EFX_VL_OverrideAS, EFX_VL_SamplingPolicy, EFX_VL_TargetFrameTimeMs, EFX_VL_MinimumBudgetRatio, 0.0, EFX_FWActive, EFX_FW6AS, EFX_FW9AS);
    const int samplingPolicyResolved = adaptiveState.policy;

    float tanV, tanH;
    EFX_VL_CameraTangentPair(EFX_FWActive, EFX_FW7RT.z, tanV, tanH);
    const float3 viewPos = EFX_RT_ViewPos(uv, depth, tanV, tanH);

    const float sceneLuma = max(EFX_Luma(src.rgb), 0.0);
    // The per-light scene responses resolve inside each light's own
    // evaluation (THIS light's Brightness Threshold / Luminance Response /
    // Ambient Response / Anisotropy through the shared EFX_VCore_ cores -

    // The shared ambient environment estimate for the per-light atmospheric

    // fetched ONCE per pixel through the shared EFX_VCore_AmbientColor ring
    // (the documented fixed-radius 9-tap pixel-isotropic ring at 0.3 x frame
    // height) while ANY light's Ambient Color Response is above 0
    // (uniform-coherent - the three per-light blends ride the same
    // environment chroma), skipped entirely otherwise (the ring's 8 marginal
    // fetches never execute).
    const bool anyAmbientColor = (EFX_VL_Light1AmbientColorResponse > 0.0)
                              || (EFX_VL_Light2AmbientColorResponse > 0.0)
                              || (EFX_VL_Light3AmbientColorResponse > 0.0);
    float3 envChroma = 0.0.xxx;
    float envLuma = 0.0;
    if (anyAmbientColor)
    {
        const float3 env = EFX_VCore_AmbientColor(uv, src.rgb, 0.3 * (float)BUFFER_HEIGHT);
        envLuma = EFX_Luma(env);
        envChroma = env * rcp(max(envLuma, EFX_EPSILON));
    }

    // The march budget: the quality ladder scaled by the resolved adaptive
    // sampling policy (the shared EFX_AdaptiveSampleCount contract; the
    // complexity signal is the depth-edge magnitude, pooled with the Shaft
    // Highlights' cross-Sobel below - one set of fetches serves both).
    const int baseSteps = (quality <= 0) ? 4 : ((quality == 1) ? 6 : ((quality == 2) ? 8 : 12));
    const bool policyUsesComplexity = (samplingPolicyResolved == 1 || samplingPolicyResolved == 3);
    // The adaptive-sampling complexity evidence: the shared EFX_Highlight_
    // cross-Sobel (Core/EchelonFX_Common.fxh) at the fixed 1-pixel kernel.

    // Highlights section the per-light highlight kernels fetch
    // their own spread-scaled evidence inside each light's evaluation, so no
    // single radius exists to pool anymore.
    float edgeComplexity = 1.0;
    if (policyUsesComplexity && depthState.usable)
        edgeComplexity = saturate(EFX_Highlight_EdgeMagnitude(uv, depth, 0.0) * 12.0);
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
                                                   edgeComplexity, EFX_VL_FrameTime,
                                                   asTargetMs, asMinRatio);
    // The jitter phase: 0 keeps the frame-stable deterministic probes
    // (bit-identical to the default march); the temporal phase comes from
    // the shared jitter source.
    const float jitterPhase = rtState.temporalJitter
        ? EFX_RT_JitterEx(pos.xy, rtState.temporalJitter, rtState.jitterPattern)
        : 0.0;
    // The world-anchor offsets: fetched only while any light is world-anchored
    // (a uniform-coherent branch - the three fetches never execute otherwise).
    const bool anyWorld = (EFX_VL_Light1Enable && EFX_VL_Light1Space == 1)
                       || (EFX_VL_Light2Enable && EFX_VL_Light2Space == 1)
                       || (EFX_VL_Light3Enable && EFX_VL_Light3Space == 1);
    float2 anchor1 = 0.0.xx, anchor2 = 0.0.xx, anchor3 = 0.0.xx;
    if (anyWorld)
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
    const bool anyAdaptation = (EFX_VL_Light1ColorAdaptation > 0.0)
                            || (EFX_VL_Light2ColorAdaptation > 0.0)
                            || (EFX_VL_Light3ColorAdaptation > 0.0);
    const float3 lightLocalChroma = anyPresetChroma ? EFX_VCore_LocalChroma(src.rgb) : 1.0.xxx;
    const float3 lightEnvChroma = anyAdaptation ? EFX_VCore_DominantChroma(uv, src.rgb) : 1.0.xxx;
    const float3 light1Color = EFX_ResolveColorPreset(EFX_VL_Light1ColorPreset, float3(1.0, 0.85, 0.6),
                                                      EFX_VL_Light1Color, src.rgb, lightLocalChroma);
    const float3 light2Color = EFX_ResolveColorPreset(EFX_VL_Light2ColorPreset, float3(0.6, 0.8, 1.0),
                                                      EFX_VL_Light2Color, src.rgb, lightLocalChroma);
    const float3 light3Color = EFX_ResolveColorPreset(EFX_VL_Light3ColorPreset, float3(1.0, 0.6, 0.8),
                                                      EFX_VL_Light3Color, src.rgb, lightLocalChroma);

    // The three lights: one identical implementation, three parameter sets.
    // Each light consumes its own scene-response controls (Brightness
    // Threshold / Luminance Response / Ambient Response / Scattering
    // Intensity / Anisotropy / Depth Perception) and its own atmospheric
    // coloring controls (Color Scattering / Ambient Color Response /
    // Saturation) - the shared environment estimate rides in once.
    const EFX_VL_LightResult l1 = EFX_VL_EvaluateLight(
        EFX_VL_Light1Enable, EFX_VL_Light1Space, EFX_VL_Light1Position, anchor1,
        light1Color, EFX_VL_Light1Intensity, EFX_VL_Light1Size, EFX_VL_Light1Bloom, EFX_VL_Light1Scale,
        EFX_VL_Light1Softness, EFX_VL_Light1Luminescence, EFX_VL_Light1Attenuation,
        EFX_VL_Light1BrightnessThreshold, EFX_VL_Light1LightingContrast, EFX_VL_Light1LuminanceResponse, EFX_VL_Light1AmbientResponse,
        EFX_VL_Light1Scattering, EFX_VL_Light1Glow, EFX_VL_Light1Anisotropy, EFX_VL_Light1DepthPerception,
        EFX_VL_Light1Highlights, EFX_VL_Light1HighlightThreshold, EFX_VL_Light1HighlightSpread, EFX_VL_Light1HighlightScattering,
        EFX_VL_Light1HighlightThickness, EFX_VL_Light1HighlightOcclusion, EFX_VL_Light1HighlightGloss,
        EFX_VL_Light1HighlightBloom, EFX_VL_Light1HighlightBlur,
        EFX_VL_Light1HighlightDepthBias, EFX_VL_Light1HighlightFalloff,
        EFX_VL_Light1AnimMode, EFX_VL_Light1AnimSpeed, EFX_VL_Light1AnimStrength,
        uv, viewPos, depth, tanV, tanH,
        rtState.enabled ? EFX_VL_RTImplementation : 0, marchSteps, rtState.rayLength,
        EFX_VL_RTStepLength, jitterPhase, EFX_VL_RTOcclusionBias,
        EFX_VL_RTOcclusionDensity, EFX_VL_AtmosphericPerspective,
        sceneLuma, timeSeconds, EFX_VL_Light1Turbulence, EFX_VL_Light1Gusts, 1.0,
        EFX_VL_Light1ColorAdaptation, EFX_VL_Light1ColorScattering,
        EFX_VL_Light1AmbientColorResponse, EFX_VL_Light1AtmosphericTint,
        EFX_VL_Light1Saturation, EFX_VL_Light1SurfaceResponse,
        src.rgb, lightEnvChroma,
        envChroma, envLuma, anyAmbientColor,
        debugMode == 9);
    const EFX_VL_LightResult l2 = EFX_VL_EvaluateLight(
        EFX_VL_Light2Enable, EFX_VL_Light2Space, EFX_VL_Light2Position, anchor2,
        light2Color, EFX_VL_Light2Intensity, EFX_VL_Light2Size, EFX_VL_Light2Bloom, EFX_VL_Light2Scale,
        EFX_VL_Light2Softness, EFX_VL_Light2Luminescence, EFX_VL_Light2Attenuation,
        EFX_VL_Light2BrightnessThreshold, EFX_VL_Light2LightingContrast, EFX_VL_Light2LuminanceResponse, EFX_VL_Light2AmbientResponse,
        EFX_VL_Light2Scattering, EFX_VL_Light2Glow, EFX_VL_Light2Anisotropy, EFX_VL_Light2DepthPerception,
        EFX_VL_Light2Highlights, EFX_VL_Light2HighlightThreshold, EFX_VL_Light2HighlightSpread, EFX_VL_Light2HighlightScattering,
        EFX_VL_Light2HighlightThickness, EFX_VL_Light2HighlightOcclusion, EFX_VL_Light2HighlightGloss,
        EFX_VL_Light2HighlightBloom, EFX_VL_Light2HighlightBlur,
        EFX_VL_Light2HighlightDepthBias, EFX_VL_Light2HighlightFalloff,
        EFX_VL_Light2AnimMode, EFX_VL_Light2AnimSpeed, EFX_VL_Light2AnimStrength,
        uv, viewPos, depth, tanV, tanH,
        rtState.enabled ? EFX_VL_RTImplementation : 0, marchSteps, rtState.rayLength,
        EFX_VL_RTStepLength, jitterPhase, EFX_VL_RTOcclusionBias,
        EFX_VL_RTOcclusionDensity, EFX_VL_AtmosphericPerspective,
        sceneLuma, timeSeconds, EFX_VL_Light2Turbulence, EFX_VL_Light2Gusts, 2.0,
        EFX_VL_Light2ColorAdaptation, EFX_VL_Light2ColorScattering,
        EFX_VL_Light2AmbientColorResponse, EFX_VL_Light2AtmosphericTint,
        EFX_VL_Light2Saturation, EFX_VL_Light2SurfaceResponse,
        src.rgb, lightEnvChroma,
        envChroma, envLuma, anyAmbientColor,
        debugMode == 9);
    const EFX_VL_LightResult l3 = EFX_VL_EvaluateLight(
        EFX_VL_Light3Enable, EFX_VL_Light3Space, EFX_VL_Light3Position, anchor3,
        light3Color, EFX_VL_Light3Intensity, EFX_VL_Light3Size, EFX_VL_Light3Bloom, EFX_VL_Light3Scale,
        EFX_VL_Light3Softness, EFX_VL_Light3Luminescence, EFX_VL_Light3Attenuation,
        EFX_VL_Light3BrightnessThreshold, EFX_VL_Light3LightingContrast, EFX_VL_Light3LuminanceResponse, EFX_VL_Light3AmbientResponse,
        EFX_VL_Light3Scattering, EFX_VL_Light3Glow, EFX_VL_Light3Anisotropy, EFX_VL_Light3DepthPerception,
        EFX_VL_Light3Highlights, EFX_VL_Light3HighlightThreshold, EFX_VL_Light3HighlightSpread, EFX_VL_Light3HighlightScattering,
        EFX_VL_Light3HighlightThickness, EFX_VL_Light3HighlightOcclusion, EFX_VL_Light3HighlightGloss,
        EFX_VL_Light3HighlightBloom, EFX_VL_Light3HighlightBlur,
        EFX_VL_Light3HighlightDepthBias, EFX_VL_Light3HighlightFalloff,
        EFX_VL_Light3AnimMode, EFX_VL_Light3AnimSpeed, EFX_VL_Light3AnimStrength,
        uv, viewPos, depth, tanV, tanH,
        rtState.enabled ? EFX_VL_RTImplementation : 0, marchSteps, rtState.rayLength,
        EFX_VL_RTStepLength, jitterPhase, EFX_VL_RTOcclusionBias,
        EFX_VL_RTOcclusionDensity, EFX_VL_AtmosphericPerspective,
        sceneLuma, timeSeconds, EFX_VL_Light3Turbulence, EFX_VL_Light3Gusts, 3.0,
        EFX_VL_Light3ColorAdaptation, EFX_VL_Light3ColorScattering,
        EFX_VL_Light3AmbientColorResponse, EFX_VL_Light3AtmosphericTint,
        EFX_VL_Light3Saturation, EFX_VL_Light3SurfaceResponse,
        src.rgb, lightEnvChroma,
        envChroma, envLuma, anyAmbientColor,
        debugMode == 9);

    float3 lightField = l1.field + l2.field + l3.field + l1.glow + l2.glow + l3.glow;
    float totalPresence = saturate(l1.presence + l2.presence + l3.presence);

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
    // (The Shaft Highlight edge boost moved INTO EFX_VL_EvaluateLight above -
    // each light boosts its own emission through the shared EFX_Highlight_

    // post-sum boost over the accumulated field is gone with the global
    // "Virtual Lights: Shaft Highlights" section. The atmospheric coloring
    // moved in there as well - each light colors its own emission through the
    // shared EFX_VCore_ color cores with its own Atmosphere controls; the

    // gone with the shared "Virtual Lights: Atmosphere" section.)

    float3 fringeDelta = 0.0.xxx;
    // When OverrideCA is OFF, this effect applies NO CA itself (the Framework
    // applies CA full-screen, so the local fringe must be zeroed to avoid
    // double-application). When OverrideCA is ON, the CA pipeline is the
    // Suite's two-tier per-feature CA Visibility architecture (the
    // AdaptiveLens Sprite / Anamorphic / Vignette CA Visibility pattern):
    //   Tier 1 - the GLOBAL CA: the centralized Chromatic Aberration group's
    //     Implementation / CA Strength / CA Spread fringe (the same
    //     EFX_CA_Fringe call the shared composite has always consumed),
    //     applied across the lights' combined presence (totalPresence). No
    //     separate visibility gate remains - CA Strength is the global gate
    //     (0 = no global fringe) and this tier applies unchanged underneath
    //     every per-light enhancement.
    //   Tier 2 - the PER-LIGHT ADDITIVE ENHANCEMENTS: each light's own CA
    //     Visibility (Virtual Light N: Color) scales an ADDITIVE copy of the
    //     SAME centralized fringe, weighted by that light's own presence (the
    //     same weight the blend/DD scoping consumes), so each light's
    //     enhancement lands only where that light contributes and is fully
    //     bypassed at 0 (the default). The tier ENHANCES - it never replaces
    //     or gates the global CA, and the lights illuminate regardless of
    //     every CA gate (the fringe computation below is the only consumer).
    if (EFX_VL_OverrideCA && caMode != 0 && caStrength > 0.0 && totalPresence > 0.0)
    {
        const float3 baseFringe = EFX_CA_Fringe(src.rgb, uv, caMode, caStrength, caLens, caSpread, 0.0);
        fringeDelta = baseFringe * (totalPresence
            + saturate(l1.presence) * saturate(EFX_VL_Light1CAVisibility)
            + saturate(l2.presence) * saturate(EFX_VL_Light2CAVisibility)
            + saturate(l3.presence) * saturate(EFX_VL_Light3CAVisibility));
    }

    // Lights illuminate independently of the CA gates - the fringe tiers above
    // only scale the chromatic fringe.
    float3 rawRGB = src.rgb + lightField;

    float3 diagnostic = 0.0.xxx;
    if (debugMode == 6) diagnostic = min(1.0, lightField * 4.0);
    else if (debugMode == 7) diagnostic = min(1.0, abs(fringeDelta) * 8.0);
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
        float debugOcclusion = (EFX_VL_Light1Enable && EFX_VL_Light1Intensity > 0.0) ? l1.visibility
                             : ((EFX_VL_Light2Enable && EFX_VL_Light2Intensity > 0.0) ? l2.visibility
                             : ((EFX_VL_Light3Enable && EFX_VL_Light3Intensity > 0.0) ? l3.visibility : 1.0));
        diagnostic = debugOcclusion.xxx;
    }
    if (debugMode >= 6 && debugMode <= 9)
        return float4(diagnostic, 1.0);

    float4 raw = float4(rawRGB, src.a);
    float region = EFX_Kernel_DepthGateD(depth, depthState, 1.0);
    // Light presence drives the per-pixel region mask and must NOT be gated
    // by any CA visibility (the lights illuminate regardless of the CA fringe
    // tiers).
    // Composite scoping (the suite-wide rule): the user's opacity applies
    // as-is - the raw layer already carries the effect's own fade - and the
    // presence factor scopes the composite REGION under the artistic blend
    // modes only, where a raw layer equal to the source (no contribution)
    // would otherwise be blended with itself (Add doubles the untouched
    // frame, Difference blacks it). Under Normal the raw layer IS the source

    // folded the presence into the opacity under the override as well
    // (a squared presence whenever both overrides were on) and left the
    // artistic modes blending the source with itself outside the effect.
    // Composite scoping (the suite-wide rule, centralized in
    // EFX_CompositeScoping): the presence scopes the composite REGION under
    // the artistic blend modes only, the user's opacity applies as-is, and

    // unconditional lightPresence pre-scale composed with the region's
    // artistic-mode presence fold into a presence-squared grain at partial
    // coverage.
    float lightPresence = saturate(totalPresence);
    float effectiveOpacity, effectiveRegion, grainPresence;
    EFX_CompositeScoping(blendMode, opacity, region, lightPresence,
                         effectiveOpacity, effectiveRegion, grainPresence);
    float3 grainDelta = EFX_Kernel_FilmGrainDelta(EFX_VL_OverrideGrain, grainState, pos.xy, raw.rgb, grainPresence, EFX_VL_Timer * 0.001, debugMode);
    float4 finalColor = EFX_CompositeMasked(src, raw, blendMode, effectiveOpacity, effectiveRegion, fringeDelta + grainDelta);
    if (EFX_VL_OverrideDD)
    {

        // Local DD is blended only into the effect's active contribution
        // region. The scoped kernel returns the composite before sampler work
        // when the region is zero; the Framework route remains full-screen.
finalColor = EFX_Kernel_DebandDitherScoped(finalColor, uv, pos.xy, ddState, debugMode, 10, saturate(region * lightPresence));
    }
    else if (debugMode >= 10 && debugMode <= 12)
    {
        // Override OFF + shared DD diagnostic view: on-demand preview of the
        // framework's global systems (the global application itself lives in
        // the framework's full-screen DebandDither pass).
        finalColor = EFX_Kernel_DebandDither(finalColor, uv, pos.xy, ddState, debugMode, 10);
    }
    // Override OFF, normal output: inherits the framework's full-screen
    // debanding & dithering application (no per-effect re-application).
    return EFX_DebugOutput(src, raw, finalColor, debugMode, 0.0.xxx, uv, EFX_FWActive,
                           depthState.layer, depthState.nearBound, depthState.farBound,
                           depthState.cull, depthState.usable);
}

// ===========================================================================
// Technique
// ===========================================================================
technique EchelonFX_VirtualLights <
    enabled = false;
    ui_label = "EchelonFX | Virtual Lights";
    ui_tooltip =
        "********************************************************\n"
        "*                                                      *\n"
        "*              EchelonFX | Virtual Lights              *\n"
        "*                                                      *\n"
        "********************************************************\n"
        "\n"
        "Three fully-configurable virtual light sources with\n"
        "Positioning, Lighting, Color and Animation subgroups\n"
        "per light.\n"
        "\n"
        "Binary Occlusion Rays: deterministic occlusion default\n"
        "Standard Ray Tracing (Light-Shaft Occlusion):\n"
        "  depth-shell march; thin occluders shade partially\n"
        "Volumetric Raymarching: Beer-Lambert march with\n"
        "  in-scattered scene-light collection\n"
        "\n"
        "Every shared system applies full-screen from the\n"
        "Framework; this effect's Override toggles restrict the\n"
        "local configuration to the active light regions. Keep\n"
        "'EchelonFX | Framework' first in the shader list.\n"
        "\n"
        "********************************************************\n"
        "";
    ui_category_order = "Virtual Lights\0Virtual Light 1\0Virtual Light 2\0Virtual Light 3\0Camera Projection\0Ray Tracing\0Adaptive Sampling\0Blending\0Film Grain\0Depth Buffer\0Chromatic Aberration\0Debanding & Dithering\0Debug\0";
>
{
    pass VirtualLightsAnchor { RenderTarget = EFX_VL_AnchorTex; VertexShader = PostProcessVS; PixelShader = EFX_VL_AnchorPS; }
    pass VirtualLightsAnchorSave { RenderTarget = EFX_VL_AnchorHistTex; VertexShader = PostProcessVS; PixelShader = EFX_VL_AnchorSavePS; }
    pass VirtualLights { VertexShader = PostProcessVS; PixelShader = EFX_VL_Pixel; }
}

