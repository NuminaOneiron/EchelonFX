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

EchelonFX | Depth of Field

Applies depth-driven defocus with foreground/background separation and
aperture-shaped bokeh.

===============================================================================*/

#include "../Core/EchelonFX_Kernel.fxh"
#include "../Core/EchelonFX_FASTSampling.fxh"
#include "../Core/EchelonFX_DepthUsable.fxh"
#include "../Core/EchelonFX_FilmGrain.fxh"
#include "../Core/EchelonFX_ChromaticAberration.fxh"
#include "../Core/EchelonFX_Upsampling.fxh"

#include "../Core/EchelonFX_SceneColor.fxh"

texture2D EFX_DOF_NearLayerTex < pooled = true; > { Width = (BUFFER_WIDTH + 1) / 2; Height = (BUFFER_HEIGHT + 1) / 2; Format = RGBA16F; };
texture2D EFX_DOF_FarLayerTex  < pooled = true; > { Width = (BUFFER_WIDTH + 1) / 2; Height = (BUFFER_HEIGHT + 1) / 2; Format = RGBA16F; };
// Half-resolution tile copy of the unsigned center circle-of-confusion (see
// EFX_DOF_CoCTilePS). The layer kernels render on exactly this pixel grid, so
// a tile value of exactly 0 proves the layer pixel under it has a zero CoC,
// therefore a zero blur radius, therefore the zero-radius bypass result -
// which lets both layer gathers skip the whole region bit-identically.
texture2D EFX_DOF_CoCTileTex < pooled = true; > { Width = (BUFFER_WIDTH + 1) / 2; Height = (BUFFER_HEIGHT + 1) / 2; Format = R16F; };
sampler2D EFX_DOF_NearLayerSampler { Texture = EFX_DOF_NearLayerTex; AddressU = CLAMP; AddressV = CLAMP; MinFilter = LINEAR; MagFilter = LINEAR; };
sampler2D EFX_DOF_FarLayerSampler  { Texture = EFX_DOF_FarLayerTex;  AddressU = CLAMP; AddressV = CLAMP; MinFilter = LINEAR; MagFilter = LINEAR; };
sampler2D EFX_DOF_CoCTileSampler { Texture = EFX_DOF_CoCTileTex; AddressU = CLAMP; AddressV = CLAMP; MinFilter = POINT; MagFilter = POINT; };
// Persistent focus state (cross-frame): current frame state and the previous
// frame store. Unpooled by policy - pooled storage is shared scratch, this is
// deterministic frame data exactly like the temporal-stabilization history.
texture2D EFX_DOF_FocusTex      < pooled = false; > { Width = 1; Height = 1; Format = RGBA16F; };
texture2D EFX_DOF_FocusStoreTex < pooled = false; > { Width = 1; Height = 1; Format = RGBA16F; };
sampler2D EFX_DOF_FocusSampler      { Texture = EFX_DOF_FocusTex; };
sampler2D EFX_DOF_FocusStoreSampler { Texture = EFX_DOF_FocusStoreTex; };

// Hidden source uniforms are declared by each effect; ReShade does not merge
// declarations between effects. The depth-availability source is retained for
// the Framework-off fallback. With Framework active, depth validity comes from
// the shared control texture.
uniform float EFX_DOF_Timer < source = "timer"; hidden = true; >;
uniform float EFX_DOF_FrameTime < source = "frametime"; hidden = true; >;
uniform int EFX_DOF_FrameCount < source = "framecount"; hidden = true; >;
uniform bool  EFX_DOF_DepthAvailable < source = "bufready_depth"; hidden = true; >;
// ReShade publishes mousepoint in window-pixel coordinates. Convert it
// to normalized UVs with ReShade::PixelSize and offset by half a pixel
// to address texel centers. Saturation keeps off-window coordinates
// within the depth texture.
uniform float2 EFX_DOF_MousePoint < source = "mousepoint"; hidden = true; >;

// ---------------------------------------------------------------------------
// "Depth of Field" group - the effect's primary group. Implementation first,
// Quality second (with the trailing Global entry resolving through the shared
// framework quality level), then the unified depth-of-field control contract.
// ---------------------------------------------------------------------------
uniform int EFX_DOF_Implementation < ui_category = "Depth of Field"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "Fast Defocus\0Foreground/Background Separated\0Soft Circle of Confusion\0Polygonal Bokeh\0Anamorphic Bokeh\0Physically-based Bokeh\0"; ui_tooltip =
        "Six methods progress from fast defocus to aperture-shaped\n"
        "physical bokeh. All require usable game depth. Use\n"
        "Autofocus to track a scene point, or disable it to set\n"
        "Focus Distance manually.";  ui_category_closed = 1;> = 0;

uniform int EFX_DOF_Quality < ui_category = "Depth of Field"; ui_label = "Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip =
        "Quality changes tap density, not blur radius. Fast Defocus,\n"
        "Foreground/Background, Soft Circle of Confusion and\n"
        "Anamorphic Bokeh use 5/9/13/21 taps. Circular Physically-\n"
        "based Bokeh uses the same counts. Polygonal Bokeh uses\n"
        "1/2/3/4 rings plus center, with half-weight vertex\n"
        "midpoints for non-circular shapes. Circle uses eight\n"
        "perimeter taps per ring. Global follows Framework Quality."; > = 1;


uniform float EFX_DOF_TapJitter < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth of Field"; ui_label = "Ring Tap Jitter"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Scatters each ring tap by a per-pixel, per-tap hash offset\n"
        "(axial/diagonal ladder: Fast Defocus, Foreground/Background\n"
        "Separated, Soft Circle of Confusion, Physically-based Bokeh\n"
        "with the Circle shape; the polygon and anamorphic ladders\n"
        "keep their fixed kernels). The offset is\n"
        "bounded to half the ring spacing, so the few-tap rings of\n"
        "the lower quality tiers read as a smooth disc instead of\n"
        "a visible ring structure. 0 (the default) keeps the fixed\n"
        "ring lattice; 1 uses the full jitter range.\n"
        ""; > = 0.0;

uniform float EFX_DOF_Strength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth of Field"; ui_label = "Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Master mix between the game image and the defocused\n"
        "result. 0 bypasses the whole effect: no layer sampling, no\n"
        "focus fetch, no fringe, and the frame is returned\n"
        "untouched in every blend mode. 1 applies the full\n"
        "circle-of-confusion contribution."; > = 1.0;

uniform float EFX_DOF_Intensity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth of Field"; ui_label = "Intensity"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip =
        "Slope of the circle-of-confusion ramp: how quickly blur\n"
        "grows as depth leaves the focal range. Values above 1\n"
        "reach the maximum radius before the full focal range is\n"
        "exhausted; values below 1 stretch the ramp. Differs from\n"
        "Focal Range (the ramp width) and Aperture (the radius\n"
        "scale)."; > = 1.0;

uniform float EFX_DOF_Aperture < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth of Field"; ui_label = "Aperture"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "Lens-aperture-style scale on the circle of confusion. 1.0\n"
        "is neutral, 0 closes the aperture entirely (no defocus\n"
        "anywhere; both layer gathers skip their work), higher\n"
        "values simulate wider apertures with larger blur discs at\n"
        "the same focal range. Scales the blur radius, not the\n"
        "focal range."; > = 1.0;

uniform float EFX_DOF_MaxRadius < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth of Field"; ui_label = "Maximum Blur Radius (Pixels)"; ui_min = 0.0; ui_max = 16.0; ui_step = 0.5; ui_tooltip =
        "Largest blur radius in pixels, reached at full circle of\n"
        "confusion. With the Polygonal Bokeh aperture kernel the\n"
        "radius is identical at every quality tier (the tiers\n"
        "change the gather tap density inside this disc). Large\n"
        "radii expose the screen-space nature of the gather (halos\n"
        "at high-contrast silhouettes); reduce Aperture if they\n"
        "appear."; > = 5.0;

uniform float EFX_DOF_NearBlur < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth of Field"; ui_label = "Near-Field Blur"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Multiplier on the blur radius inside the near field\n"
        "(closer than the focus plane). 0 keeps the foreground\n"
        "sharp and blurs only the background (the default); 1\n"
        "applies the full radius."; > = 0.0;

uniform float EFX_DOF_FarBlur < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth of Field"; ui_label = "Far-Field Blur"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Multiplier on the blur radius inside the far field (beyond\n"
        "the focus plane). 0 keeps the background sharp and blurs\n"
        "only the foreground; 1 applies the full radius (the\n"
        "default)."; > = 1.0;

uniform int EFX_DOF_PhysicalBokehHeader < ui_type = "radio"; ui_category = "Depth of Field"; ui_label = " "; ui_text = "\nDepth of Field : Lens Geometry"; ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below configure lens geometry."; > = 0;

uniform float EFX_DOF_FocalLength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth of Field"; ui_label = "Focal Length (100mm units)"; ui_min = 0.1; ui_max = 3.0; ui_step = 0.05; ui_tooltip =
        "Physically-based Bokeh only: lens focal length in hundreds\n"
        "of millimeters (1.0 = 100mm, the default; 0.5 = 50mm, a\n"
        "wider lens with a smaller circle of confusion; 2.0 =\n"
        "200mm, a telephoto with a larger one). Focal Length\n"
        "squared divided by F Number scales the lens-derived blur.\n"
        "Neutral for the other implementations."; > = 1.0;

uniform float EFX_DOF_FNumber < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth of Field"; ui_label = "F Number (f-stops)"; ui_min = 1.0; ui_max = 22.0; ui_step = 0.1; ui_tooltip =
        "Physically-based Bokeh only: lens f-number (aperture\n"
        "ratio). Lower values (wider aperture, e.g. 1.4) give a\n"
        "larger circle of confusion (more blur); higher values\n"
        "(stopped down, e.g. 8.0) a smaller one. Focal Length\n"
        "squared divided by F Number scales the lens-derived blur.\n"
        "Neutral for the other implementations."; > = 2.8;

uniform float EFX_DOF_BokehScale < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth of Field"; ui_label = "Bokeh Scale"; ui_min = 0.5; ui_max = 3.0; ui_step = 0.05; ui_tooltip =
        "Uniform scale on the gather radius of every implementation:\n"
        "multiplies the circle-of-confusion radius so the bokeh\n"
        "disc grows (or shrinks below 1.0) in both axes without\n"
        "changing the focus solve or the field classification.\n"
        "1.0 leaves the radius untouched."; > = 1.0;

uniform int EFX_DOF_BokehHighlightsHeader < ui_type = "radio"; ui_category = "Depth of Field"; ui_label = " "; ui_text = "\nDepth of Field : Bokeh Response"; ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below configure bokeh response."; > = 0;

uniform float EFX_DOF_BokehThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth of Field"; ui_label = "Bokeh Threshold"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Luminance above which highlight-aware bokeh weighting\n"
        "begins, in scene-referred units (Polygonal, Anamorphic and\n"
        "Physically-based Bokeh; every tap at or above 1.0\n"
        "counts as a full highlight, so HDR highlights saturate the\n"
        "gate): taps brighter than this contribute proportionally\n"
        "more energy, the classic photographic bokeh behavior."; > = 0.7;

uniform float EFX_DOF_BokehIntensity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth of Field"; ui_label = "Bokeh Intensity"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "Gain of the highlight-aware bokeh weighting above the\n"
        "Bokeh Threshold. 0 gives every tap equal weight (no bokeh\n"
        "pop); higher values make bright lights dominate inside the\n"
        "blur discs (up to 4.0). The gather stays energy-normalized\n"
        "through the weight sum, so a disc never exceeds its\n"
        "brightest tap. Used by Polygonal, Anamorphic and\n"
        "Physically-based Bokeh."; > = 0.4;

uniform int EFX_DOF_BokehTintMode < ui_category = "Depth of Field"; ui_label = "Bokeh Tint Mode"; ui_type = "combo"; ui_items = "Natural\0Chroma\0Chromaticity Luma\0Luminance Hue\0Source\0Custom\0"; ui_tooltip =
        "Natural, Chroma, Chromaticity Luma, Luminance Hue, Source,\n"
        "Custom. Natural is the default. The hybrid modes use Bokeh\n"
        "Tint as the palette anchor and affect only shaped\n"
        "highlight discs."; > = 0;

uniform float3 EFX_DOF_BokehTint < ui_category = "Depth of Field"; ui_label = "Bokeh Tint"; ui_type = "color"; ui_tooltip =
        "Tint applied to the shaped highlight bokeh discs while\n"
        "Bokeh Tint Mode is Custom; the general defocus blur keeps\n"
        "the source color. The default matches the Natural preset's\n"
        "warm-neutral cast, so Custom starts exactly where Natural\n"
        "is."; > = float3(1.0, 0.96, 0.90);

uniform int EFX_DOF_PolygonalBokehHeader < ui_type = "radio"; ui_category = "Depth of Field"; ui_label = " "; ui_text = "\nDepth of Field : Polygonal Bokeh"; ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below configure polygonal bokeh."; > = 0;
uniform int EFX_DOF_BokehShape < ui_category = "Depth of Field"; ui_label = "Bokeh Shape"; ui_type = "combo"; ui_items = "Hexagon\0Triangle\0Square\0Pentagon\0Heptagon\0Octagon\0Circle\0"; ui_tooltip =
        "Aperture polygon of the Polygonal Bokeh implementation,\n"
        "and of Physically-based Bokeh whenever a non-Circle shape\n"
        "is selected: each gather ring visits the chosen polygon's\n"
        "vertices at the ring's radius fraction, so the highlight\n"
        "bokeh takes the aperture's N-fold geometry."; > = 0;

uniform float EFX_DOF_BokehRotation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth of Field"; ui_label = "Bokeh Rotation (Degrees)"; ui_min = -180.0; ui_max = 180.0; ui_step = 1.0; ui_tooltip =
        "Rotation of the aperture polygon in degrees for Polygonal\n"
        "Bokeh (and Physically-based Bokeh with a non-Circle\n"
        "shape): rotates the bokeh shape and its highlight\n"
        "clusters. The gather cost is unchanged. Ignored by the\n"
        "other implementations."; > = 0.0;

uniform float EFX_DOF_BladeCurvature < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth of Field"; ui_label = "Blade Curvature"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Polygonal Bokeh (and Physically-based Bokeh with a\n"
        "non-Circle shape): rounds the aperture polygon's corners\n"
        "toward its inscribed circle the way curved diaphragm\n"
        "blades do. 0 keeps the sharp polygon (the default);\n"
        "1.0 gives a fully rounded shape. Ignored by the Circle\n"
        "shape and the other implementations."; > = 0.0;

uniform bool EFX_DOF_UseFASTCircleSampling < ui_category = "Depth of Field"; ui_label = "FAST Circle Sampling"; ui_tooltip =
        "Use EA's UniformCircle FAST samples for circular Polygonal\n"
        "Bokeh. Non-circular apertures retain their own kernels.\n"
        "Requires ReShade 5.9+. Disabled by default."; > = false;

uniform float EFX_DOF_OpticalVignette < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth of Field"; ui_label = "Optical Vignette"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip =
        "Polygonal Bokeh (and Physically-based Bokeh with a\n"
        "non-Circle shape): edge darkening of the bokeh, the\n"
        "cat's-eye effect of a real lens whose barrel partially\n"
        "occludes the aperture off-axis. 0 = no darkening (the\n"
        "default)."; > = 0.0;

uniform float EFX_DOF_SphericalAberration < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth of Field"; ui_label = "Spherical Aberration"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Polygonal Bokeh and Physically-based Bokeh (polygon\n"
        "shapes): spherical aberration of the aperture. Positive\n"
        "values (undercorrected) brighten the aperture rim, giving\n"
        "the soft glowing bokeh of an undercorrected lens; negative\n"
        "values (overcorrected) brighten the core for the harsher\n"
        "look of an overcorrected lens."; > = 0.0;

uniform int EFX_DOF_AnamorphicBokehHeader < ui_type = "radio"; ui_category = "Depth of Field"; ui_label = " "; ui_text = "\nDepth of Field : Anamorphic Bokeh"; ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below configure anamorphic bokeh."; > = 0;

uniform float EFX_DOF_Anamorphic < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth of Field"; ui_label = "Anamorphic Stretch"; ui_min = 1.0; ui_max = 8.0; ui_step = 0.1; ui_tooltip =
        "Horizontal elongation of the Anamorphic Bokeh aperture\n"
        "ellipse (1.0 = round). The vertical reach shrinks to\n"
        "1/sqrt of the stretch, so the effective squeeze ratio is\n"
        "stretch^1.5 (about 2.4:1 at the default 1.8, 8:1 at 4.0,\n"
        "22.6:1 at 8.0); for a 2x cinema squeeze set about 1.6.\n"
        "Bright highlights smear horizontally. Ignored by the other\n"
        "implementations."; > = 1.8;

uniform float EFX_DOF_AnamorphicSpread < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth of Field"; ui_label = "Anamorphic Spread"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip =
        "Anamorphic Bokeh only: how much the stretch grows with\n"
        "distance from the screen center. 0 (the default) = uniform\n"
        "stretch everywhere; higher values make the bokeh rounder\n"
        "at the screen center and more elongated toward the edges,\n"
        "like a real anamorphic lens."; > = 0.0;

uniform float EFX_DOF_AnamorphicAlignment < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth of Field"; ui_label = "Anamorphic Alignment"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Anamorphic Bokeh only: how much the ellipse axis rotates\n"
        "toward the screen-center radial direction. 0 (the default)\n"
        "= horizontal stretch; higher values make the ellipse\n"
        "follow the radial direction so off-axis highlights bend\n"
        "around the screen center, like a real anamorphic lens.\n"
        "Neutral for the other implementations."; > = 0.0;

uniform int EFX_DOF_LayerReconstructionHeader < ui_type = "radio"; ui_category = "Depth of Field"; ui_label = " "; ui_text = "\nDepth of Field : Layer Reconstruction"; ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below configure layer reconstruction."; > = 0;

uniform bool EFX_DOF_EdgeAwareLift < ui_category = "Depth of Field"; ui_label = "Edge-Aware Layer Lift"; ui_tooltip =
        "Opt-in composite lift: the half-resolution near/far layers\n"
        "are upsampled with a depth-agreement-weighted\n"
        "joint-bilateral filter instead of plain bilinear."; > = false;

uniform float EFX_DOF_LiftDepthThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth of Field"; ui_label = "Lift Depth Threshold"; ui_min = 0.005; ui_max = 0.1; ui_step = 0.005; ui_tooltip =
        "Depth-agreement threshold of the Edge-Aware Layer Lift as\n"
        "a fraction of the pixel's depth: a layer texel's weight\n"
        "falls to half when its depth differs from the pixel's by\n"
        "this fraction. Smaller values track silhouettes harder\n"
        "(sharper edges, more disocclusion fallbacks); larger\n"
        "values tolerate depth variation (softer edges)."; > = 0.02;

uniform float EFX_DOF_ForegroundHoleFill < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth of Field"; ui_label = "Foreground Hole Fill"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "For depth-aware implementations, gathers nearby background\n"
        "taps behind blurred foreground silhouettes. The fill is\n"
        "composited beneath the near layer to reduce edge shrinkage.\n"
        "Needs Near-Field Blur above 0 (the fill backs the near layer);\n"
        "0 disables the additional gather."; > = 0.0;
// Tier 2 opt-in composite lift (the shared EchelonFX_Common.fxh bilateral
// upsample core): the half-resolution near/far layers lift edge-aware
// against the receiver's full-resolution depth instead of plain bilinear.

// ---------------------------------------------------------------------------
// Focus System: autofocus, target selection, temporal smoothing and manual focus distance.
uniform bool EFX_DOF_Autofocus < ui_category = "Focus System"; ui_label = "Enable Autofocus"; ui_tooltip =
        "Resolve the focus plane from the scene depth each frame\n"
        "instead of the Focus Distance slider: a 9-point ring\n"
        "around the Autofocus Target (or the mouse position while\n"
        "Mouse-Driven Focus is on) is averaged with nearer samples\n"
        "weighted more, so the focus locks onto the closest subject\n"
        "under the target like a viewfinder.";  ui_category_closed = 1;> = false;
uniform float2 EFX_DOF_AutofocusTarget < __UNIFORM_SLIDER_FLOAT2 ui_category = "Focus System"; ui_label = "Autofocus Target"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip =
        "Screen point (normalized coordinates) the autofocus ring\n"
        "samples around. Place it over the subject that should stay\n"
        "in focus. Used only while Autofocus is enabled and\n"
        "Mouse-Driven Focus is off."; > = float2(0.5, 0.5);
uniform float EFX_DOF_AutofocusSpread < __UNIFORM_SLIDER_FLOAT1 ui_category = "Focus System"; ui_label = "Autofocus Spread"; ui_min = 0.0; ui_max = 0.2; ui_step = 0.005; ui_tooltip =
        "Radius of the autofocus depth ring in normalized screen\n"
        "units. Larger spreads average a wider scene area (more\n"
        "stable, less precise); 0 samples exactly the target point."; > = 0.05;
uniform bool EFX_DOF_MouseFocus < ui_category = "Focus System"; ui_label = "Enable Mouse-Driven Focus"; ui_tooltip =
        "Moves the autofocus target to the current mouse position\n"
        "each frame (requires Autofocus). The Focus Target & Depth\n"
        "debug view marks the active target."; > = false;
uniform float EFX_DOF_FocusSmoothing < __UNIFORM_SLIDER_FLOAT1 ui_category = "Focus System"; ui_label = "Focus Smoothing"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Temporal glide of the focus plane, frame-rate independent.\n"
        "0 snaps to the new focus instantly; higher values glide\n"
        "proportionally slower, like a rack focus. The glide runs\n"
        "in reciprocal-depth (diopter) space, the response of a\n"
        "real focus ring. Applies to autofocus changes and Focus\n"
        "Distance changes alike."; > = 0.5;
uniform float EFX_DOF_FocusDepth < __UNIFORM_SLIDER_FLOAT1 ui_category = "Focus System"; ui_label = "Focus Distance"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip =
        "Manual focus plane in normalized linearized depth (0 =\n"
        "near plane, 1 = far plane). Used directly while Autofocus\n"
        "is off, and as the fallback while no usable depth and no\n"
        "focus history exist (with history the previous focus is\n"
        "held instead). Check the Depth Buffer debug view before\n"
        "tuning."; > = 0.35;
uniform float EFX_DOF_FocusRange < __UNIFORM_SLIDER_FLOAT1 ui_category = "Focus System"; ui_label = "Focal Range"; ui_min = 0.005; ui_max = 0.5; ui_step = 0.005; ui_tooltip =
        "Ramp half-width: the circle of confusion grows linearly\n"
        "from zero at the focus plane to the maximum radius at this\n"
        "distance (the Intensity-scaled ramp). Halving the value\n"
        "doubles the defocus slope. Near Focal Range and Far Focal\n"
        "Range below override each side when they are above 0."; > = 0.12;
uniform float EFX_DOF_NearRange < __UNIFORM_SLIDER_FLOAT1 ui_category = "Focus System"; ui_label = "Near Focal Range"; ui_min = 0.0; ui_max = 0.5; ui_step = 0.005; ui_tooltip =
        "Ramp half-width on the camera side of the focus plane: the\n"
        "circle of confusion grows linearly from zero at the plane to\n"
        "the maximum radius at this distance (real lenses defocus\n"
        "asymmetrically: the near field usually falls off faster than\n"
        "the far field). 0 (the default) follows the shared Focal\n"
        "Range; a positive value overrides the near side only."; > = 0.0;
uniform float EFX_DOF_FarRange < __UNIFORM_SLIDER_FLOAT1 ui_category = "Focus System"; ui_label = "Far Focal Range"; ui_min = 0.0; ui_max = 0.5; ui_step = 0.005; ui_tooltip =
        "Ramp half-width on the far side of the focus plane: the\n"
        "circle of confusion grows linearly from zero at the plane to\n"
        "the maximum radius at this distance. 0 (the default) follows\n"
        "the shared Focal Range; a positive value overrides the far\n"
        "side only."; > = 0.0;

// ---------------------------------------------------------------------------
// Shared framework systems. Order: Blending -> Film Grain -> Depth Buffer ->
// Chromatic Aberration -> Debanding & Dithering -> Debug. Each group resolves
// through the centralized EchelonFX kernel contract with its own Override
// toggle first; disabling an override inherits the framework globals,
// enabling it uses the local values (stored local values are never destroyed
// by switching).
// ---------------------------------------------------------------------------
uniform bool EFX_DOF_OverrideBlend < ui_category = "Blending"; ui_category_toggle = 1; ui_label = "Override Blending Mode"; ui_tooltip =
        "When enabled, this effect uses its local Blend Mode and\n"
        "Opacity. Otherwise, it follows the Framework blending\n"
        "settings.";  ui_category_closed = 1;> = false;
uniform int EFX_DOF_Blend < ui_category = "Blending"; ui_label = "Blend Mode"; ui_type = "combo"; ui_items = "Normal\0Add\0Screen\0Multiply\0Overlay\0Soft Light\0Hard Light\0Difference\0Lighten\0Darken\0Color Dodge\0Color Burn\0Exclusion\0Hue\0Saturation\0Color\0Luminosity\0Linear Burn\0Linear Dodge\0Vivid Light\0Linear Light\0Pin Light\0Hard Mix\0"; ui_tooltip =
        "Selects how this effect is composited with the source\n"
        "image. Normal uses the standard effect composite; other\n"
        "modes apply the selected blend operation."; > = 0;
uniform float EFX_DOF_Opacity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Blending"; ui_label = "Opacity"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Final mix between the game image and the composited depth\n"
        "of field. It applies as-is: the raw layer already carries\n"
        "the defocus presence, so sharp pixels are never touched."; > = 1.0;

// Film Grain group. The Framework grain pass remains full-screen; this
// toggle adds a local grain stage only within the defocus contribution region.
uniform bool EFX_DOF_OverrideGrain < ui_category = "Film Grain"; ui_category_toggle = 1; ui_label = "Override Film Grain"; ui_tooltip =
        "Adds this effect's local Film Grain within its active\n"
        "region, after the Framework's full-screen grain pass.\n"
        "Disabled: no local grain is added.";  ui_category_closed = 1;> = false;
uniform int EFX_DOF_Grain < ui_category = "Film Grain"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "None\0Emulsion\0Energy Conservative\0Digital Sensor\0Gaussian Multiplicative\0Rotated Perlin\0Density Perlin\0Simplex Gradient\0Quantized Halide\0Correlated Grain\0"; ui_tooltip =
        "Selects the shared grain family. The order groups emulsion,\n"
        "energy-conservative and sensor-domain noise, structured\n"
        "gradient fields, then quantized and correlated variants.\n"
        "These are distinct noise models, not a quality scale."; > = 0;
uniform float EFX_DOF_GrainAmount < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Amount"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the framework's Film Grain Amount - only\n"
        "active when Override Film Grain is enabled. Strength of\n"
        "the grain (0 bypasses before any noise evaluation)."; > = 0.0;
uniform float EFX_DOF_GrainSize < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Size"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "LOCAL override of the framework's Film Grain Size - only\n"
        "active when Override Film Grain is enabled. Grain cell\n"
        "size in pixels."; > = 1.0;
uniform float EFX_DOF_GrainAnchor < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Anchor"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the framework's Grain Anchor - only\n"
        "active when Override Film Grain is enabled. The luminance\n"
        "the grain response is centered on."; > = 0.18;
uniform float EFX_DOF_GrainShadowReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Shadow Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the framework's Grain Shadow Reach -\n"
        "only active when Override Film Grain is enabled. How far\n"
        "below the anchor the grain response fades out."; > = 0.18;
uniform float EFX_DOF_GrainHighlightReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Highlight Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the framework's Grain Highlight Reach -\n"
        "only active when Override Film Grain is enabled. How far\n"
        "above the anchor the grain response fades out."; > = 0.5;
uniform float EFX_DOF_GrainDecorrelation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Color Decorrelation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "LOCAL override of the framework's Grain Color\n"
        "Decorrelation - only active when Override Film Grain is\n"
        "enabled. Mix between monochrome grain and independent\n"
        "per-channel dye-layer grain."; > = 0.0;

uniform float EFX_DOF_GrainAnimationSpeed < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Film Grain"; ui_label = "Grain Animation Speed";
    ui_min = 0.0; ui_max = 4.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the Framework Grain Animation Speed.\n"
        "0 freezes the selected pattern; 1 is nominal; higher values\n"
        "accelerate its flicker or shimmer. Used only while Override\n"
        "Film Grain is enabled.";
> = 1.0;
uniform bool EFX_DOF_OverrideDepth < ui_category = "Depth Buffer"; ui_category_toggle = 1; ui_label = "Override Depth Buffer"; ui_tooltip =
        "When enabled, this effect uses its local Depth Range\n"
        "settings. Otherwise, it follows the Framework depth\n"
        "settings.";  ui_category_closed = 1;> = false;
uniform int EFX_DOF_DepthLayer < ui_category = "Depth Buffer"; ui_label = "Depth Range"; ui_type = "combo"; ui_items = "Full Screen\0Foreground\0Midground\0Background\0Midground + Background\0Custom Range\0"; ui_tooltip =
        "Limits where the effect renders, in ReShade normalized\n"
        "linearized depth. Full Screen lets the circle of confusion\n"
        "drive the region at zero extra cost - the defocus kernels\n"
        "still consume depth everywhere, because focus, circle of\n"
        "confusion and near/far separation fundamentally require\n"
        "it."; > = 0;
uniform float EFX_DOF_DepthNear < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Near Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip =
        "Near culling point for the Custom Range preset, in\n"
        "normalized linearized depth (0 = near plane). Ignored by\n"
        "the other presets."; > = 0.0;
uniform float EFX_DOF_DepthFar < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Far Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip =
        "Far culling point for the Custom Range preset, in\n"
        "normalized linearized depth (1 = far plane / sky). Ignored\n"
        "by the other presets."; > = 1.0;
uniform float EFX_DOF_DepthCull < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Culling Softness"; ui_min = 0.0; ui_max = 0.25; ui_step = 0.005; ui_tooltip =
        "Width of the smooth transition at both culling points. 0\n"
        "produces a hard step; larger values feather the near/far\n"
        "boundaries so the gate never shows as a visible edge."; > = 0.02;

uniform bool EFX_DOF_OverrideCA < ui_category = "Chromatic Aberration"; ui_category_toggle = 1; ui_label = "Override Chromatic Aberration"; ui_tooltip =
        "Adds local chromatic aberration within this effect's\n"
        "active region, after the Framework's full-screen CA pass.\n"
        "Disabled: no local CA is added.";  ui_category_closed = 1;> = false;

uniform int EFX_DOF_CA < ui_category = "Chromatic Aberration"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "None\0RGB Shift\0Radial Zoom\0Lens Profile\0Spectral Dispersion\0Spectral Fringe\0"; ui_tooltip =
        "Selects the local CA style: channel and radial shifts,\n"
        "the Lens Profile model, then spectral dispersion and\n"
        "spectral fringe reconstruction."; > = 0;

uniform float EFX_DOF_CAStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Chromatic Aberration"; ui_label = "CA Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Displacement magnitude of the selected\n"
        "chromatic-aberration style, additionally scaled by the\n"
        "circle of confusion (zero in focus, full strength at half\n"
        "the maximum CoC). 0 disables the fringing entirely."; > = 0.1;

uniform float EFX_DOF_CASpread < __UNIFORM_SLIDER_FLOAT1 ui_category = "Chromatic Aberration"; ui_label = "CA Spread"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip =
        "Scales the spatial spread of the chromatic-aberration\n"
        "fringe: 1.0 (the default) keeps each style's calibrated\n"
        "displacement, higher values widen the fringe, lower values\n"
        "tighten it (0 collapses the channels into one achromatic\n"
        "sample). Applies only while 'Override Chromatic\n"
        "Aberration' is enabled; otherwise the framework's global\n"
        "spread is inherited."; > = 1.0;

uniform float EFX_DOF_CAFarFieldCutoff < __UNIFORM_SLIDER_FLOAT1 ui_category = "Chromatic Aberration"; ui_label = "CA Far-Field Cutoff"; ui_min = 1.0; ui_max = 32.0; ui_step = 0.5; ui_tooltip =
        "Ramp steepness of the far-field fringe: the local\n"
        "aberration reaches full strength 1/value past the focus\n"
        "plane in normalized depth (8 = 0.125, 32 = 0.031, 1 = only\n"
        "at the far plane). The fringe is zero at and in front of\n"
        "the focus plane (where the subject sits in third-person\n"
        "view) and ramps up with the signed circle of confusion."; > = 8.0;

uniform float EFX_DOF_CARadialPower < __UNIFORM_SLIDER_FLOAT1 ui_category = "Chromatic Aberration"; ui_label = "CA Radial Power"; ui_min = 0.5; ui_max = 4.0; ui_step = 0.1; ui_tooltip =
        "Physically-based Bokeh only, while Override Chromatic\n"
        "Aberration is enabled: additive CA boost concentrated at\n"
        "the circle-of-confusion edge, where chromatic separation\n"
        "is most visible. 1.0 (the default) = no change; higher\n"
        "values raise the fringe smoothly from the CoC center up to\n"
        "(value x CA) at full defocus. No effect on the other\n"
        "implementations."; > = 1.0;

uniform float EFX_DOF_CAStreakAxis < __UNIFORM_SLIDER_FLOAT1 ui_category = "Chromatic Aberration"; ui_label = "CA Streak Axis"; ui_min = 0.5; ui_max = 4.0; ui_step = 0.1; ui_tooltip =
        "Anamorphic Bokeh only, while Override Chromatic Aberration\n"
        "is enabled and the CA Implementation is not None: adds a\n"
        "horizontal streak component on top of the selected CA\n"
        "fringe, along the anamorphic squeeze axis."; > = 2.0;

uniform float EFX_DOF_CABladeEdgeGain < __UNIFORM_SLIDER_FLOAT1 ui_category = "Chromatic Aberration"; ui_label = "CA Blade Edge Gain"; ui_min = 0.0; ui_max = 3.0; ui_step = 0.05; ui_tooltip =
        "Polygonal Bokeh only, while Override Chromatic Aberration\n"
        "is enabled: scales the local CA gain with the circle of\n"
        "confusion."; > = 1.0;

// Preserve the original DoF CA combo indices used by saved presets while
// routing the selector to the shared chromatic-aberration implementation IDs.
// The shared order is 0 None, 1 RGB Shift, 2 Radial Zoom, 3 Spectral
// Dispersion, 4 Spectral Fringe, 5 Lens Profile.
int EFX_DOF_CA_Stable()
{
    switch (EFX_DOF_CA)
    {
        case 0: return 0;
        case 1: return 1;
        case 2: return 2;
        case 3: return 5; // Lens Profile
        case 4: return 3; // Spectral Dispersion
        case 5: return 4; // Spectral Fringe
        default: return EFX_DOF_CA;
    }
}
#define EFX_DOF_CA EFX_DOF_CA_Stable()

// ---------------------------------------------------------------------------
// Debanding & Dithering group - the per-effect counterpart of the
// framework globals, applied to this effect's composite output through the
// shared kernel stage (Override toggle first; inherits the framework globals
// while OFF; stored values survive switching in either direction).
// ---------------------------------------------------------------------------
uniform bool EFX_DOF_OverrideDD < ui_category = "Debanding & Dithering"; ui_category_toggle = 1; ui_label = "Override Debanding & Dithering"; ui_tooltip =
        "Adds local debanding and dithering within this effect's\n"
        "active region, after the Framework's full-screen pass.\n"
        "Disabled: no local DD is applied.";  ui_category_closed = 1;> = false;
uniform int EFX_DOF_DebandMode < ui_category = "Debanding & Dithering"; ui_label = "Debanding System"; ui_type = "combo"; ui_items = "Off\0Standard\0Advanced\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Debanding\n"
        "system' selector, applied to this effect's composite\n"
        "output only while 'Override Debanding & Dithering' is\n"
        "enabled. Off costs nothing; Standard runs one neighborhood\n"
        "pass at the resolved sampling quality; Advanced runs two\n"
        "passes, the second at a doubled radius, for wider banding\n"
        "steps."; > = 0;
uniform float EFX_DOF_DebandStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Debanding Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Per-effect counterpart of the framework's 'Debanding\n"
        "strength' slider: how far threshold-accepted neighborhood\n"
        "evidence may pull this effect's output toward the local\n"
        "average. Applies only while 'Override Debanding &\n"
        "Dithering' is enabled."; > = 0.75;
uniform float EFX_DOF_DebandThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Banding Detection Threshold"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "Per-effect counterpart of the framework's 'Banding\n"
        "detection threshold' slider, in LSB units of the resolved\n"
        "output bit depth: samples within this distance count as\n"
        "banding evidence, anything beyond is preserved as detail.\n"
        "Applies only while 'Override Debanding & Dithering' is\n"
        "enabled."; > = 1.0;
uniform int EFX_DOF_DebandSampling < ui_category = "Debanding & Dithering"; ui_label = "Sampling Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Sampling\n"
        "quality' selector: Performance and Balanced sample 4 taps\n"
        "in one iteration, Quality and Ultra run two iterations (8\n"
        "taps) with Ultra fading acceptance smoothly. Global\n"
        "follows the shared quality level of the 'EchelonFX |\n"
        "Framework' effect. Applies only while 'Override Debanding\n"
        "& Dithering' is enabled."; > = 4;
uniform int EFX_DOF_DitherMode < ui_category = "Debanding & Dithering"; ui_label = "Dithering System"; ui_type = "combo"; ui_items = "Off\0Ordered\0Blue Noise\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Dithering\n"
        "system' selector, applied to this effect's composite\n"
        "output after debanding: Off, Ordered (deterministic 8x8\n"
        "Bayer) or Blue Noise (the framework-shared original\n"
        "high-pass-ranked dither tile, point-sampled and tiled)."; > = 0;
uniform float EFX_DOF_DitherStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Dithering Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Per-effect counterpart of the framework's 'Dithering\n"
        "strength' slider: 1.0 is the classic full-scale dither\n"
        "(+/- 0.5 LSB of the resolved output bit depth). Applies\n"
        "only while 'Override Debanding & Dithering' is enabled."; > = 1.0;
uniform int EFX_DOF_OutputBitDepth < ui_category = "Debanding & Dithering"; ui_label = "Output Bit Depth"; ui_type = "combo"; ui_items = "Auto\06-bit\08-bit\010-bit\016-bit\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Output bit\n"
        "depth' selector: Auto resolves through ReShade's\n"
        "documented runtime macros (reported back-buffer depth, 10\n"
        "bits on the HDR10 encodings, half an FP16 mantissa step on\n"
        "scRGB); the manual entries override the detection. Applies\n"
        "only while 'Override Debanding & Dithering' is enabled."; > = 0;

uniform int EFX_DOF_Debug < ui_category = "Debug"; ui_label = "Debug View"; ui_type = "combo"; ui_items = "Normal\0Split Screen A/B\0Raw Effect\0Absolute Difference\0Signed Contribution\0Depth Buffer\0Circle of Confusion / Depth\0Near Layer\0Far Layer\0Near/Far Classification\0Focus Target & Depth\0Banding Detection\0Debanding Contribution\0Dithering Signal\0"; ui_tooltip =
        "Selects diagnostic views for depth, circle of confusion,\n"
        "near and far layers, focus targeting, and shared debanding\n"
        "and dithering data.";  ui_category_closed = 1;> = 0;

// ---------------------------------------------------------------------------
// Shared circle-of-confusion model. Every implementation resolves the ramp,
// the classification and the radius through these helpers so the six kernels
// can never drift apart.
// ---------------------------------------------------------------------------
// Per-field focal range resolution (extracted from the
// duplicated inline form in CoCRamp and FocusDebug so the two cannot drift).
// The side of the focus plane the sample sits on selects its override slider;
// a 0 override (every stored preset and the shipped default) follows the shared
// 'Focal range' slider, which keeps the default symmetric ramp bit-identical.
float EFX_DOF_FocalRange(float delta)
{
    float range = (delta < 0.0) ? max(EFX_DOF_NearRange, 0.0) : max(EFX_DOF_FarRange, 0.0);
    return (range > 0.0) ? range : max(EFX_DOF_FocusRange, 0.001);
}

// Circle-of-confusion ramp in [0,1]: depth distance from the focus plane
// normalized by the focal range and scaled by the Intensity slope.
// The physical implementation uses the thin-lens CoC form |depth - focus| / depth.
// Its depth denominator produces stronger near-field defocus; the depth floor
// keeps the expression finite at the near plane. Focal length and f-number set
// the optical scale, while Intensity controls the final blur magnitude.
float EFX_DOF_CoCRampPhysical(float depth, float focus)
{
    float delta = depth - focus;
    float range = EFX_DOF_FocalRange(delta);
    float lensScale = (EFX_DOF_FocalLength * EFX_DOF_FocalLength) / max(EFX_DOF_FNumber, 1.0);
    // A small depth floor prevents a singularity at the near plane.
    float depthGuarded = max(depth, 1.0e-3);
    float physicalCoC = abs(delta) * lensScale / depthGuarded;
    float centerCoC = saturate(physicalCoC / range * max(EFX_DOF_Intensity, 0.0));
    return centerCoC;
}
float EFX_DOF_CoCRamp(float depth, float focus)
{
    float result = 0.0;
    if (EFX_DOF_Implementation == 5)
        result = EFX_DOF_CoCRampPhysical(depth, focus);
    else
    {
        float delta = depth - focus;
        float range = EFX_DOF_FocalRange(delta);
        result = saturate(abs(delta) / range * max(EFX_DOF_Intensity, 0.0));
    }
    return result;
}

// Near-field classification gate in [0,1] for signed CoC (negative means
// nearer than focus). The fixed transition width keeps the near/far boundary
// independent of quality tier and the selected blur implementation.
float EFX_DOF_NearGate(float signedCoC)
{
    const float width = 0.0074;
    return 1.0 - smoothstep(-width, width, signedCoC);
}

// Field gate for the classification mode of an implementation: the smooth
// band (Soft Circle of Confusion, Polygonal/Anamorphic Bokeh) or the hard
// focus-plane step (Foreground/Background Separated).
float EFX_DOF_ClassificationGate(float signedCoC, bool nearLayer, bool hardMode)
{
    float g = hardMode ? ((signedCoC < 0.0) ? 1.0 : 0.0) : EFX_DOF_NearGate(signedCoC);
    return nearLayer ? g : 1.0 - g;
}

// Shared per-tap weight for depth-aware kernels. The final weight combines
// spatial kernel support, near/far classification, CoC response and a
// CoC-normalized bilateral depth-edge term. Keeping centerCoC in the
// signature makes every implementation use the same weighting contract.
//
// Normalize the absolute depth difference by the smaller of the tap and
// center CoC radii. This makes edge rejection scale with defocus: the same
// depth delta is treated consistently across blur sizes. Using the smaller
// CoC radius protects silhouettes when a foreground tap is paired with a
// far-field center (and vice versa), reducing foreground/background bleed
// without over-rejecting small-CoC detail. The 0.015 radius floor keeps the
// denominator finite for in-focus taps.
float EFX_DOF_TapWeight(float spatial, float tapGate, float tapCoC, float centerCoC, float depthDelta)
{
    float cocWeight = lerp(0.20, 1.0, tapCoC);
    float cocRef = max(min(tapCoC, centerCoC), 0.015);
    float bilateral = depthDelta / max(cocRef, EFX_EPSILON);

    float depthEdge = rcp(1.0 + bilateral * 8.0);
    return spatial * tapGate * cocWeight * depthEdge;
}

// Highlight-aware bokeh weighting emphasizes taps above the selected
// threshold. The shared weight sum keeps the resulting color normalized.
// Highlight excess is 0 at or below the threshold and 1 at full highlight.
// Bokeh Tint uses the same signal so it affects shaped highlight discs only.
float EFX_DOF_BokehExcess(float3 tapColor)
{
    float threshold = saturate(EFX_DOF_BokehThreshold);
    return saturate((EFX_Luma(tapColor) - threshold) / max(1.0 - threshold, 0.05));
}

// Per-pixel constants shared by every accumulation call of one layer pass.
struct EFX_DOF_LayerCtx
{
    float  focus;         // resolved focus depth (from the persistent state)
    float  centerDepth;   // linearized depth of this pixel
    float  centerCoC;     // circle-of-confusion ramp at this pixel
    bool   nearLayer;     // true: gathering the near field
    bool   hardMode;      // true: hard focus-plane classification (impl 1)
    bool   depthAware;    // false: Fast Defocus (no per-tap depth work)
    bool   fillOnly;       // true: background-only gather behind a near-field center
    bool   bokehWeight;
    float3 bokehTint;     // the resolved disc tint (the centralized Custom
                          // Preset table): multiplies the highlight discs'
                          // COLOR through the excess-gated lerp in the
                          // accumulation. 1.0 (Source) keeps each tap's own
                          // scene color - the neutral multiplier.
    float  colorScale;    // Per-tap color multiplier. Cat-eye aperture shading
                          // darkens the disc rim without changing normalized
                          // tap weights. 1.0 preserves the accumulated color.
};

// One accumulation tap. Depth-aware kernels sample the tap depth and run the
// full shared weight chain; the depth-free Fast Defocus kernel applies the
// geometry weight only. The bokeh implementations
// additionally tint ONLY the shaped bokeh discs (the highlight
// taps that form them): the Bokeh Tint factor
// is gated by the tap's highlight excess, so the general defocus blur keeps
// the source color and the soft filmic profile.

void EFX_DOF_Accumulate(float2 uv, float spatial, EFX_DOF_LayerCtx ctx, inout float3 accum, inout float weightSum)
{
    // The tap fetches go straight to the shared samplers: EFX_SampleColor and

    // explicit clamp here recomputed the identical clamped coordinate a second
    // (and third, per depth-aware tap) time per tap - clamp(clamp(uv)) is
    // exactly clamp(uv), so passing uv unchanged is bit-identical and drops
    // one redundant clamp per gather tap (up to 64+ taps per half-res pixel
    // on the Polygonal Bokeh kernels).
    float3 tapColor = EFX_SampleColor(uv).rgb;
    float tapDepth = ctx.centerDepth;
    if (ctx.depthAware)
        tapDepth = EFX_SampleDepth(uv);
    float tapCoC = ctx.centerCoC;
    float w = spatial;
    if (ctx.depthAware)
    {
        float tapSigned = tapDepth - ctx.focus;
        float tapGate = EFX_DOF_ClassificationGate(tapSigned, ctx.nearLayer, ctx.hardMode);
        tapCoC = EFX_DOF_CoCRamp(tapDepth, ctx.focus);
        // Hole-fill taps intentionally collect background evidence across the
        // foreground depth discontinuity. Classification still rejects near
        // taps; only the bilateral depth-delta term is relaxed for this mode.
        w = ctx.fillOnly
            ? spatial * tapGate * lerp(0.20, 1.0, tapCoC)
            : EFX_DOF_TapWeight(spatial, tapGate, tapCoC, ctx.centerCoC, abs(ctx.centerDepth - tapDepth));
    }
    if (ctx.bokehWeight)
    {
        // The Bokeh Tint applies ONLY to the shaped bokeh
        // discs (the highlight taps), gated by the tap's highlight excess, so
        // the general defocus blur is untouched. Bit-identical in Source
        // mode: the resolved tint is exactly 1.0, so the excess-gated lerp
        // is a no-op and every tap keeps its own color (the shipped Natural
        // default applies its warm-neutral cast).
        // Highlight detection runs on the untinted source color so the tint
        // never changes which taps read as bokeh highlights.
        float excess = EFX_DOF_BokehExcess(tapColor);
        w *= 1.0 + max(EFX_DOF_BokehIntensity, 0.0) * excess * 4.0;
        float3 discColor = lerp(tapColor, tapColor * ctx.bokehTint, excess);
        // The ctx color scale rides the accumulated COLOR only (never the
        // weight sum): coverage must stay a faithful gather-survival signal
        // (see EFX_DOF_LayerCtx.colorScale).
        accum += discColor * (w * ctx.colorScale);
    }
    else
        accum += tapColor * (w * ctx.colorScale);
    weightSum += w;
}

// The center tap, fed with the values the layer pass already fetched (the
// pre-pass source sample and the pixel's own linearized depth): identical
// weight chain to EFX_DOF_Accumulate at the pixel's own coordinates, where
// the tap's circle of confusion collapses to ctx.centerCoC, the depth delta
// collapses to 0 and the color/depth texels are exactly the pre-fetched ones
// - so the ladder center never re-fetches either texel.
void EFX_DOF_AccumulateCenter(float3 tapColor, float tapDepth, EFX_DOF_LayerCtx ctx, inout float3 accum, inout float weightSum)
{
    float w = 1.5;
    if (ctx.depthAware)
    {
        float tapGate = ctx.fillOnly
            ? 0.0
            : EFX_DOF_ClassificationGate(tapDepth - ctx.focus, ctx.nearLayer, ctx.hardMode);
        w = EFX_DOF_TapWeight(1.5, tapGate, ctx.centerCoC, ctx.centerCoC, 0.0);
    }
    if (ctx.bokehWeight)
    {
        // Same bokeh-disc-only tint and sharpness gating as EFX_DOF_Accumulate:
        // the center tap's own highlight excess drives both, so the center
        // contribution matches the ring taps (bit-identical in Source mode -
        // the resolved tint is exactly 1.0).
        float excess = EFX_DOF_BokehExcess(tapColor);
        w *= 1.0 + max(EFX_DOF_BokehIntensity, 0.0) * excess * 4.0;
        float3 discColor = lerp(tapColor, tapColor * ctx.bokehTint, excess);
        accum += discColor * (w * ctx.colorScale); // colorScale hardening: the only call site carries 1.0 here (the vignette rides the per-ring copies), bit-identical
    }
    else
        accum += tapColor * (w * ctx.colorScale); // same hardening as the disc branch above
    weightSum += w;
}

// Full-ladder spatial weight sum (the coverage normalizer): center 1.5,
// axial ring 4 x 1.0, Balanced diagonal ring 4 x 0.85, Quality dilated axial
// ring 4 x 0.45, Ultra dilated diagonal + outer axial rings 4 x 0.28 + 4 x 0.22.
float EFX_DOF_LadderExpected(int quality)
{
    float e = 1.5 + 4.0;
    if (quality >= 1) e += 4.0 * 0.85;
    if (quality >= 2) e += 4.0 * 0.45;
    if (quality >= 3) e += 4.0 * 0.28 + 4.0 * 0.22;
    return e;
}

// Shared axial/diagonal tap ladder (implementations 0, 1, 2 and 5 with the
// Circle shape). The
// center tap is consumed by the caller through EFX_DOF_AccumulateCenter (its
// color/depth texels are already fetched); this ladder contributes the rings.
// Taps grow monotonically with quality: 4 (Performance), 8 (Balanced), 12
// (Quality), 20 (Ultra) ring taps plus the center. px already carries the
// field radius and any anamorphic stretch.
void EFX_DOF_Ladder(float2 uv, float2 px, int quality, EFX_DOF_LayerCtx ctx, inout float3 accum, inout float weightSum)
{
    // Five statically bounded, explicitly rolled rings keep one accumulator
    // call site and avoid expanding its inlined color/depth sampling tree.
    px *= (quality >= 3) ? (1.0 / 3.677) : ((quality >= 2) ? (1.0 / 1.8) : 1.0);
    const int ringCount = (quality >= 3) ? 5
                        : (quality >= 2) ? 3
                        : (quality >= 1) ? 2 : 1;
    // Loop-invariant hash coordinate of the opt-in tap jitter.
    const float2 jitterPixel = uv * float2(BUFFER_WIDTH, BUFFER_HEIGHT);
    [loop]
    for (int ring = 0; ring < 5; ++ring)
    {
        if (ring < ringCount)
        {
            const bool diagonal = (ring == 1 || ring == 3);
            const float diagonalScale = (ring == 1) ? 0.70710678 : 2.6;
            const float axialScale = (ring == 0) ? 1.0
                                   : (ring == 2) ? 1.8
                                                 : 3.4;
            const float spatial = (ring == 0) ? 1.0
                                : (ring == 1) ? 0.85
                                : (ring == 2) ? 0.45
                                : (ring == 3) ? 0.28
                                              : 0.22;
            [loop]
            for (int tap = 0; tap < 4; ++tap)
            {
                float2 direction;
                if (diagonal)
                {
                    const float signX = (tap == 1 || tap == 3) ? -1.0 : 1.0;
                    const float signY = (tap >= 2) ? -1.0 : 1.0;
                    direction = float2(signX, signY) * diagonalScale;
                }
                else if (tap == 0)
                    direction = float2(1.0, 0.0) * axialScale;
                else if (tap == 1)
                    direction = float2(-1.0, 0.0) * axialScale;
                else if (tap == 2)
                    direction = float2(0.0, 1.0) * axialScale;
                else
                    direction = float2(0.0, -1.0) * axialScale;

                // Opt-in ring-tap jitter: every tap draws its own hash offset
                // (bounded to half the base ring spacing), so the few-tap
                // rings scatter into a disc while staying centered on average.
                [branch] if (EFX_DOF_TapJitter > 0.0)
                {
                    float2 tapSalt = float2((float)ring * 4.0 + (float)tap,
                                            (float)ring * 7.0 - (float)tap * 3.0) * 17.0;
                    direction += (float2(EFX_Deband_Hash12(jitterPixel + tapSalt),
                                         EFX_Deband_Hash12(jitterPixel + tapSalt + 53.1)) - 0.5)
                                 * saturate(EFX_DOF_TapJitter);
                }
                EFX_DOF_Accumulate(uv + px * direction, spatial, ctx, accum, weightSum);
            }
        }
    }
}

// Polygon-ring aperture ladder (Polygonal Bokeh). Each ring visits the
// aperture polygon's vertices at its own radius fraction, so the tap pattern
// keeps the polygon's N-fold vertex geometry (Circle = 8 taps at the
// half-sector offsets, a round ring). Ring count grows with quality:
// 1 / 2 / 3 / 4 rings x the polygon vertex count, plus the caller's center.
int EFX_DOF_PolygonVertexCount()
{
    // Hexagon, Triangle, Square, Pentagon, Heptagon, Octagon, Circle (ring of 8).
    return (EFX_DOF_BokehShape == 1) ? 3 : (EFX_DOF_BokehShape == 2) ? 4
         : (EFX_DOF_BokehShape == 3) ? 5 : (EFX_DOF_BokehShape == 4) ? 7
         : (EFX_DOF_BokehShape == 5) ? 8 : (EFX_DOF_BokehShape == 6) ? 8 : 6;
}

// Smooth filmic aperture window: taps keep full weight through 80% of the

// ring weights gave polygon bokeh discs hard polygon-outline edges and
// visible ring banding at the larger radii; the window gives filmic discs
// and hides the finite-vertex "circle" approximation. The polygon coverage
// normalizer below mirrors this function exactly, so layer brightness stays
// normalized.
float EFX_DOF_ApertureWindow(float ringFraction)
{
    float window = 1.0 - 0.75 * smoothstep(0.8, 1.0, ringFraction);
    // Spherical aberration positive (undercorrected) brightens
    // the aperture rim, producing the soft, glowing bokeh of a real lens
    // with undercorrected spherical aberration; negative (overcorrected)
    // brightens the aperture core, producing the harsher bokeh of an
    // overcorrected lens. Bit-identical at 0 (the default): both scales
    // collapse to 1.0 and lerp(1, 1, rim) returns 1.0.
    float sa = EFX_DOF_SphericalAberration;
    float rim = smoothstep(0.5, 1.0, ringFraction);
    float rimScale = 1.0 + max(sa, 0.0) * 0.5;
    float coreScale = 1.0 + max(-sa, 0.0) * 0.5;
    return window * lerp(coreScale, rimScale, rim);
}

// reference optical (cat's-eye) vignette: the real-
// lens cat's-eye darkening at field edges, the cosine-fourth-law form.
// Real lens apertures are partially occluded by the lens barrel at wide
// angles, producing the characteristic cat's-eye shape on off-axis
// highlights. The classic photographic cos^4(theta) form models this: a
// tap at the disc's outer ring at field angle theta has weight
// cos^4(theta) * (1 - sin(theta) * discRadius). The pixel's screen
// radius is the field-angle proxy (a unit vector at the corner is ~45
// degrees off-axis), and the ring's fraction is the disc-radius term.
// Combined with the existing ring-fraction form (which models the
// aperture's own radial darkening), this produces the cat's-eye at the
// screen edges where real lenses show it. Bit-identical at OpticalVignette
// 0 (the default). The 0.25 floor on the result keeps the cat's-eye from
// inverting at extreme settings and matches the aperture window's minimum,
// so the outer ring stays at the same minimum brightness.
// The pixel-invariant part of the optical-vignette response (the
// cosine-fourth field factor and the squared field radius), hoisted out of
// the per-ring evaluation: every ring of a layer pixel reads the same

// rsqrt/pow pair once per ring (up to 4 times per layer pixel).
// Bit-identical results - the per-ring form below consumes exactly these
// two values.
void EFX_DOF_FieldVignetteBase(float2 uv, out float r2, out float cos4)
{
    float2 d = uv - 0.5;
    r2 = dot(d, d) * 4.0;  // 0 at center, 1 at edge midpoints, 2 at corner
    float cosTheta = rsqrt(1.0 + r2);  // cos(atan(r)) = 1/sqrt(1+r^2)
    cos4 = pow(max(cosTheta, 0.0), 4.0);
}
float EFX_DOF_FieldVignette(float r2, float cos4, float ringFraction)
{
    float result = 1.0;
    if (!(EFX_DOF_OpticalVignette <= 0.0))
    {
        float occlusion = saturate(sqrt(saturate(r2)) * ringFraction * saturate(EFX_DOF_OpticalVignette));
        result = lerp(1.0, max(cos4 * (1.0 - occlusion), 0.25), saturate(EFX_DOF_OpticalVignette * 0.5));
    }
    return result;
}

void EFX_DOF_PolygonLadder(float2 uv, float2 px, int quality, EFX_DOF_LayerCtx ctx, inout float3 accum, inout float weightSum)
{
    // Hoisted field-vignette base: one evaluation per pixel, shared by rings.
    float fieldR2 = 0.0, fieldCos4 = 1.0;
    if (EFX_DOF_OpticalVignette > 0.0)
        EFX_DOF_FieldVignetteBase(uv, fieldR2, fieldCos4);

    const int vertexCount = EFX_DOF_PolygonVertexCount();
    const bool circle = (EFX_DOF_BokehShape == 6);
    const int ringCount = quality + 1;
    const float rotation = radians(EFX_DOF_BokehRotation);
    const float TWO_PI = 6.2831853;
    const float apothemCos = cos(3.14159265 / (float)vertexCount);
    // Blade Curvature rounds the polygon's corners by moving the vertex
    // taps toward the inscribed circle (the edge midpoints already sit on
    // it). At 0 the multiplier is exactly 1.0 (the sharp polygon); the Circle
    // shape has no blades and keeps its ring radius.
    const float bladeRadiusScale = circle
        ? 1.0 : lerp(1.0, apothemCos, saturate(EFX_DOF_BladeCurvature));

    // Keep these loops rolled and statically bounded. Expanding the
    // polygon trigonometry and accumulation body would create an oversized
    // aperture-gather program with unnecessary code and register pressure.
    [loop]
    for (int ring = 0; ring < 4; ++ring)
    {
        if (ring < ringCount)
        {
            const float ringFraction = (float)(ring + 1) / (float)ringCount;
            const float ringWeight = EFX_DOF_ApertureWindow(ringFraction);
            EFX_DOF_LayerCtx ringCtx = ctx;
            ringCtx.colorScale = EFX_DOF_FieldVignette(fieldR2, fieldCos4, ringFraction);
            const int tapCount = circle ? vertexCount : (vertexCount * 2);

            [loop]
            for (int tap = 0; tap < 16; ++tap)
            {
                if (tap < tapCount)
                {
                    // Use floating index math to keep the polygon path
                    // available to D3D9/SM3 without integer bitwise ALU.
                    const float vertex = circle ? (float)tap : floor((float)tap * 0.5);
                    const bool edgeMidpoint = !circle && (frac((float)tap * 0.5) > 0.0);
                    const float angle = rotation + TWO_PI * (vertex + (circle ? 0.5 : 0.0)) / (float)vertexCount;
                    float2 sampleUV;
                    float sampleWeight = ringWeight;
                    if (edgeMidpoint)
                    {
                        const float nextAngle = rotation + TWO_PI * (vertex + 1.0) / (float)vertexCount;
                        const float midAngle = (angle + nextAngle) * 0.5;
                        const float apothem = ringFraction * apothemCos;
                        sampleUV = uv + px * (float2(cos(midAngle), sin(midAngle)) * apothem);
                        sampleWeight *= 0.5;
                    }
                    else
                    {
#if EFX_FAST_SAMPLING_AVAILABLE
                        if (circle && EFX_DOF_UseFASTCircleSampling)
                        {
                            // FAST points sample the same uniform circular
                            // aperture while preserving per-ring weights,
                            // center contribution and coverage normalization.
                            const float2 disk = EFX_FAST_UniformCircleSample(
                                floor(uv / ReShade::PixelSize),
                                (float)EFX_DOF_FrameCount * (float)(vertexCount * ringCount)
                                    + (float)(ring * vertexCount + tap));
                            sampleUV = uv + px * disk;
                            sampleWeight = EFX_DOF_ApertureWindow(saturate(length(disk)));
                            ringCtx.colorScale = EFX_DOF_FieldVignette(
                                fieldR2, fieldCos4, saturate(length(disk)));
                        }
                        else
#endif
                        {
                            sampleUV = uv + px * (float2(cos(angle), sin(angle)) * (ringFraction * bladeRadiusScale));
                        }
                    }
                    EFX_DOF_Accumulate(sampleUV, sampleWeight, ringCtx, accum, weightSum);
                }
            }
        }
    }
}

// Polygon coverage normalizer: center 1.5 plus, per active ring, the vertex
// count scaled by the same aperture window the ladder applies. Keeping this
// in exact sync with EFX_DOF_PolygonLadder keeps coverage (and therefore
// composite brightness) tier- and window-invariant.
float EFX_DOF_PolygonExpected(int quality)
{
    int ringCount = quality + 1;
    bool circle = (EFX_DOF_BokehShape == 6);
    int vertexCount = EFX_DOF_PolygonVertexCount();
    float result = 1.5;
#if EFX_FAST_SAMPLING_AVAILABLE
    if (circle && EFX_DOF_UseFASTCircleSampling)
    {
        float meanWindow = 0.0;
        [unroll]
        for (int bin = 0; bin < 16; ++bin)
        {
            const float radius = sqrt(((float)bin + 0.5) / 16.0);
            meanWindow += EFX_DOF_ApertureWindow(radius);
        }
        meanWindow *= 1.0 / 16.0;
        result = 1.5 + (float)(vertexCount * ringCount) * meanWindow;
    }
    else
#endif
    {
        float e = 1.5;
        [unroll]
        for (int ring = 0; ring < 4; ++ring)
        {
            if (ring < ringCount)
            {
                float ringFraction = (float)(ring + 1) / (float)ringCount;
                float ringWeight = EFX_DOF_ApertureWindow(ringFraction);
                e += (float)vertexCount * ringWeight;
                if (!circle)
                    e += (float)vertexCount * ringWeight * 0.5;
            }
        }
        result = e;
    }
    return result;
}

// The anamorphic ladder distributes four angularly spaced taps over
// each active ring. The caller passes the area-preserving per-axis stretch
// in px and the radial-alignment rotation in rot; each unit-circle tap is
// scaled by the per-axis stretch and then rotated into the radial frame.
// Ring radii and weights mirror EFX_DOF_Ladder, so
// EFX_DOF_LadderExpected remains the coverage normalizer.
void EFX_DOF_AnamorphicLadder(float2 uv, float2 px, float2 rot, int quality,
                               EFX_DOF_LayerCtx ctx, inout float3 accum, inout float weightSum)
{
    const float TWO_PI = 6.2831853;
    // Keep the maximum elliptical radius fixed as quality adds wider rings.
    // The tier changes sample density without changing apparent defocus size.
    px *= (quality >= 3) ? (1.0 / 3.4)
         : ((quality >= 2) ? (1.0 / 1.8) : 1.0);
    const int ringCount = (quality >= 3) ? 5 : max(quality + 1, 1);

    // A fixed rolled bound keeps the trigonometric gather at one accumulator
    // call site; the guard selects the rings for the resolved quality tier.
    [loop]
    for (int ring = 0; ring < 5; ++ring)
    {
        if (ring < ringCount)
        {
            const float radius = (ring <= 1) ? 1.0
                               : (ring == 2) ? 1.8
                               : (ring == 3) ? 2.6
                                             : 3.4;
            const float phase = (ring == 1 || ring == 3) ? 0.5 : 0.0;
            const float ringWeight = (ring == 0) ? 1.0
                                   : (ring == 1) ? 0.85
                                   : (ring == 2) ? 0.45
                                   : (ring == 3) ? 0.28
                                                 : 0.22;
            [loop]
            for (int i = 0; i < 4; ++i)
            {
                const float theta = TWO_PI * ((float)i + phase) / 4.0;
                float2 dir = float2(cos(theta), sin(theta)) * radius;
                // Scale into the anamorphic ellipse first, then rotate the
                // scaled offset: rotating the unit direction before the
                // component-wise stretch only moves the taps along the same
                // axis-aligned ellipse for every alignment angle.
                float2 scaled = px * dir;
                dir = float2(scaled.x * rot.x - scaled.y * rot.y,
                             scaled.x * rot.y + scaled.y * rot.x);
                EFX_DOF_Accumulate(uv + dir, ringWeight, ctx, accum, weightSum);
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Layer passes. Both passes run the active implementation's kernel for their
// own field; the alpha channel carries the normalized coverage (how much
// valid same-field data survived), which the composite uses as the layer's
// presence signal. Quality resolves through the shared framework Global
// mechanism (texels 0-2 are fetched as the uniform triplet; texel 1 carries
// the framework's depth-presence verdict, which the layer passes consume for
// their degenerate-depth early-out).
// ---------------------------------------------------------------------------
float4 EFX_DOF_FilterLayer(float2 uv, bool nearLayer, int quality, EFX_DepthState depthState, int debugMode)
{
    // The far layer can also carry a background-only fill for near-field
    // centers. It uses the Near Blur radius and remains disabled by default.
    const bool holeFillRequested = !nearLayer
        && EFX_DOF_Implementation != 0
        && EFX_DOF_ForegroundHoleFill > 0.0
        && EFX_DOF_NearBlur > 0.0;
    float4 result = 0.0.xxxx;
    // Keep the original zero-strength bypass before the source fetch.
    const bool fieldDebugActive = debugMode >= 7 && debugMode <= 8;
    const bool fieldActive = fieldDebugActive
        || ! (nearLayer ? (EFX_DOF_NearBlur <= 0.0)
                        : (EFX_DOF_FarBlur <= 0.0 && !holeFillRequested));
    if (fieldActive)
    {
        float4 src = EFX_SampleColor(uv);
        result = float4(src.rgb, 0.0);
        if (depthState.usable)
        {

    // Tile early-out (bit-identical): the CoC tile pass (EFX_DOF_CoCTilePS)
    // stores the exact unsigned center CoC of this very pixel grid position.
    // A tile value of exactly 0 means centerCoC == 0 here, which forces
    // radius == 0 below and hits the zero-radius bypass - returning the
    // untouched source with zero coverage is then exactly what the kernel
    // would have produced, so the whole gather (and its per-tap depth
    // sampling) is skipped for free in every fully-in-focus region (menus,
    // in-focus regions and wide focal ranges).
    if (!(tex2Dlod(EFX_DOF_CoCTileSampler, float4(uv, 0.0, 0.0)).r <= 0.0))
    {

    float centerDepth = EFX_SampleDepth(uv);
    // Depth-range band gate: under a named depth-range preset the composite
    // discards everything outside the band through the shared depth gate (the
    // region factor is exactly 0 there in every blend mode), so the full
    // gather runs for nothing. The shared EFX_Kernel_DepthGateD helper
    // centralizes the band-range resolution and the !usable/layer<=0
    // collapse: with presence 1.0 it returns exactly the band mask the
    // composite gate uses, so a <= 0 verdict here means the composite output
    // is provably the untouched source and the kernel folds to the same
    // zero-coverage state the other fast paths return. (Both passes evaluate
    // the same gate math on their own sample grids: at depth discontinuities
    // inside the transition feather the half-res verdict can differ from the
    // composite's full-res one by up to one layer texel - the same class of
    // half-res approximation the CoC tile and the per-tap depth-aware weights
    // already make.) The layer debug views 7-8 keep the kernel alive
    // regardless, exactly like the strength-zero exemption.
    if (fieldDebugActive || !(EFX_Kernel_DepthGateD(centerDepth, depthState, 1.0) <= 0.0))
    {

    float focus = tex2Dlod(EFX_DOF_FocusSampler, float4(0.5, 0.5, 0.0, 0.0)).r;
    float signedCoC = centerDepth - focus;
    float centerCoC = EFX_DOF_CoCRamp(centerDepth, focus);
    // Fast Defocus: no per-tap depth to reject through the bilateral chain,
    // so the CoCRamp shaping alone governs its response (the depth-aware
    // implementations express their depth rejection through the bilateral
    // weight in EFX_DOF_TapWeight).
    bool hardMode = (EFX_DOF_Implementation == 1);
    bool depthAware = (EFX_DOF_Implementation != 0);
    // Only the far-layer gather can act as a fill source, and only where its
    // ordinary far-field classification would otherwise return no coverage.
    const float layerGate = EFX_DOF_ClassificationGate(signedCoC, nearLayer, hardMode);
    const float nearFillWeight = EFX_DOF_NearGate(signedCoC);
    // Match the composite's fill transition so hard-mode classification does
    // not run a background gather in the near/focus feather where it is unused.
    const bool fillOnly = holeFillRequested && depthAware
        && nearFillWeight >= 0.998 && layerGate <= 0.002;
    if (!(layerGate <= 0.002 && !fillOnly))
    {

    // All quality tiers sample the same blur radius; higher tiers increase
    // tap density rather than changing apparent defocus. The fill uses the
    // foreground center's near-field radius; standard far gathers remain
    // controlled by Far Blur.
    float radius = EFX_DOF_MaxRadius * centerCoC * max(EFX_DOF_Aperture, 0.0)
                 * ((nearLayer || fillOnly) ? saturate(EFX_DOF_NearBlur) : saturate(EFX_DOF_FarBlur));
    // Bokeh Scale: every implementation scales its gather radius uniformly in
    // both axes so the bokeh disc enlarges (or shrinks below 1.0) without
    // touching the focus solve or the field classification (1.0 is exact).
    radius *= max(EFX_DOF_BokehScale, 0.05);
    // Zero-radius exact bypass: with the aperture closed (Aperture 0), the
    // radius ceiling at 0 or a field multiplier at 0 no blur radius exists, so
    // the kernel cannot produce defocus. Without this guard the half-texel
    // floor of the tap spacing below (max(radius, 0.5)) still gathered a
    // subtle half-texel blur where the documented contract promises none
    // ("0 closes the aperture entirely", "0 keeps the foreground sharp"), and
    // both half-resolution gathers ran for nothing. Returning the untouched
    // source with zero coverage makes the contract exact and skips the kernel.
    if (!(radius <= 0.0))
    {
    float coverage = depthAware ? 0.0 : centerCoC;
    float2 px = ReShade::PixelSize * max(radius, 0.5);

    EFX_DOF_LayerCtx ctx;
    ctx.focus = focus;
    ctx.centerDepth = centerDepth;
    ctx.centerCoC = centerCoC;
    ctx.nearLayer = nearLayer;
    ctx.hardMode = hardMode;
    ctx.depthAware = depthAware;
    ctx.fillOnly = fillOnly;
    ctx.bokehWeight = (EFX_DOF_Implementation == 3 || EFX_DOF_Implementation == 4 || EFX_DOF_Implementation == 5);
    // The bokeh disc tint, resolved ONCE per pixel through the centralized
    // Color Preset table (Core/EchelonFX_SceneColor.fxh): Natural is the subtle
    // warm-neutral cast real optical bokeh carries (the same value the
    // Bokeh Tint control defaults to); Chroma couples the disc tint to the
    // CENTER PIXEL's own light-source chromaticity through the local
    // luminance-normalized estimate - no neighborhood fetch, so a bright
    // source elsewhere on screen cannot tint these discs (the ring ghost);
    // Source resolves to the neutral 1.0 multiplier - each tap keeps its own
    // scene color (lerp(tap, tap * 1, excess) = tap, bit-identical in that
    // mode); the two hybrid modes derive their chroma and luminance from the
    // center texel's source color and the Bokeh Tint control;
    // Custom multiplies the discs by the Bokeh Tint color. Resolved once here
    // instead of per tap: the excess-gated lerp in
    // the accumulation consumes the same value for every tap of the pixel.
    ctx.bokehTint = 1.0.xxx;
    if (ctx.bokehWeight)
    {
        const float3 bokehChroma = (EFX_DOF_BokehTintMode == EFX_PRESET_CHROMA)
            ? EFX_VCore_LocalChroma(src.rgb) : 1.0.xxx;
        // The two hybrid modes derive their chromaticity / luminance from the
        // center texel's own color (a constant white source would collapse
        // Chromaticity Luma to flat grey and Luminance Hue to Custom).
        ctx.bokehTint = EFX_ResolveColorPreset(EFX_DOF_BokehTintMode, float3(1.0, 0.96, 0.90),
                                               EFX_DOF_BokehTint, max(src.rgb, 0.0.xxx), bokehChroma);
    }
    ctx.colorScale = 1.0;

    float3 accum = 0.0;
    float weightSum = 0.0;
    // Center tap from the pre-fetched texels (see EFX_DOF_AccumulateCenter);
    // the implementation ladders below contribute the ring taps only.
    EFX_DOF_AccumulateCenter(src.rgb, centerDepth, ctx, accum, weightSum);
    if (EFX_DOF_Implementation == 3)
    {
        EFX_DOF_PolygonLadder(uv, px, quality, ctx, accum, weightSum);
        coverage = saturate(weightSum / EFX_DOF_PolygonExpected(quality));
    }
    else if (EFX_DOF_Implementation == 4)
    {
        // Anamorphic ellipse: horizontal stretch on the tap offsets with the
        // vertical reach shrunk to 1/sqrt(stretch) (0.745 at the default 1.8,
        // 0.354 at the maximum 8.0). The tap area therefore grows as
        // sqrt(stretch), not stays constant - the gather density per screen
        // area drops slightly as the ellipse elongates, which keeps the
        // smear's total energy governed by the coverage normalizer.
        float stretch = max(EFX_DOF_Anamorphic, 1.0);
        // Cinematic Radial is the exclusive anamorphic mode: the stretch
        // grows with distance from the screen center (the radial spread)
        // and the ellipse axis rotates toward the radial direction so
        // highlights "bend" around the center. At Anamorphic Spread = 0
        // and Anamorphic Alignment = 0 (the defaults), this reduces to
        // uniform horizontal stretch (bit-identical to the default behavior).
        float2 d = uv - 0.5;
        float distFromCenter = saturate(length(d * 2.0));
        float effectiveStretch = clamp(lerp(stretch, lerp(1.0, stretch, distFromCenter), EFX_DOF_AnamorphicSpread), 1.0, stretch);
        // Area-preservation form (sx, sy) = (stretch, rsqrt(stretch))
        // preserves the gather energy (the ellipse area grows as sqrt(stretch),
        // not stretch^2, so the smear's total energy stays governed by the
        // coverage normalizer).
        float2 anamorphicPx = px * float2(effectiveStretch, rsqrt(effectiveStretch));
        float sa = 0.0, ca = 1.0;
        // atan2(0, 0) at the exact screen centre (odd buffer sizes) has an
        // implementation-defined result; the direction is irrelevant there,
        // so keep the neutral axis.
        [branch] if (dot(d, d) > 0.0)
        {
            float angle = atan2(d.y, d.x);
            sincos(angle * EFX_DOF_AnamorphicAlignment, sa, ca);
        }
        // True-ellipse sweep the dedicated AnamorphicLadder sweeps
        // taps around a real ellipse per ring (cos(theta) * sx, sin(theta) * sy)
        // instead of the axial/diagonal diamond-square pattern of EFX_DOF_Ladder,
        // and the radial-alignment rotation applies to each tap offset INSIDE
        // the sweep (a rotated ellipse, not a rotated scale vector - the

        // per-axis, which collapsed the rotated ellipse toward a circle).
        EFX_DOF_AnamorphicLadder(uv, anamorphicPx, float2(ca, sa), quality, ctx, accum, weightSum);
        coverage = saturate(weightSum / EFX_DOF_LadderExpected(quality));
    }
    else if (EFX_DOF_Implementation == 5)
    {
        // Physically-based Bokeh the physical thin-lens CoC drives
        // an aperture-shaped gather through EFX_DOF_PolygonLadder when a non-
        // Circle BokehShape is selected, so the physical near/far asymmetry
        // expresses through a real aperture polygon. Circle (BokehShape 6)
        // falls back to the axial/diagonal ladder (the smooth circular
        // gather). The coverage normalizer mirrors the ladder choice so
        // composite brightness stays tier- and shape-invariant.
        if (EFX_DOF_BokehShape != 6)
        {
            EFX_DOF_PolygonLadder(uv, px, quality, ctx, accum, weightSum);
            coverage = saturate(weightSum / EFX_DOF_PolygonExpected(quality));
        }
        else
        {
            EFX_DOF_Ladder(uv, px, quality, ctx, accum, weightSum);
            coverage = saturate(weightSum / EFX_DOF_LadderExpected(quality));
        }
    }
    else if (EFX_DOF_Implementation == 2)
    {
        // Soft Circle of Confusion: the standard circular gather ladder
        // (the general-purpose smooth defocus, no special aperture shaping).
        EFX_DOF_Ladder(uv, px, quality, ctx, accum, weightSum);
        coverage = saturate(weightSum / EFX_DOF_LadderExpected(quality));
    }
    else
    {
        // Fast Defocus and Foreground/Background Separated share the axial/
        // diagonal ladder; Fast Defocus's depth-free form differs only in its
        // coverage signal (the CoC ramp itself - no depth-aware evidence).
        EFX_DOF_Ladder(uv, px, quality, ctx, accum, weightSum);
        coverage = ctx.depthAware ? saturate(weightSum / EFX_DOF_LadderExpected(quality)) : centerCoC;
    }
    result = float4(accum / max(weightSum, EFX_EPSILON), saturate(coverage));
    }
    }
    }
    }
    }
    }
    return result;
}

// Per-tile circle-of-confusion probe: stores the exact unsigned center CoC
// (the same expression the layer kernels evaluate) for this half-resolution
// pixel grid position, so the layer passes can skip fully-in-focus regions
// bit-identically (see EFX_DOF_FilterLayer). One linearized depth tap per
// half-res texel - a quarter of a full-screen sweep - runs after the focus
// store and before both layer gathers. Early-outs mirror the layer passes'
// own gating: no usable depth or a strength-zero frame without the layer
// debug views leaves the tile at 0 (the layers return the same untouched
// state through their own fast paths, so the tile value is never consumed).
float4 EFX_DOF_CoCTilePS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    // Use the Framework depth-availability scan when active and the local
    // depth-source uniform as the fallback when Framework is inactive.
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW1 = EFX_Kernel_Texel(1);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_DOF_FrameCount);
    if (!EFX_Kernel_DepthUsable(EFX_DOF_DepthAvailable, EFX_FWActive, EFX_FW1))
        return 0.0;
    // Strength-zero fast path with the exact exemption the layer passes use:
    // under the layer debug views 7-8 the layers keep computing even at
    // strength zero, so the tile must keep probing there too (otherwise the
    // early-out it feeds would blank those diagnostic views). No debug view
    // consumes the tile itself, so outside the exemption it can always skip.
    const int debugMode = EFX_Kernel_Debug(EFX_DOF_Debug, EFX_FWActive, (int)EFX_FW2.a);
    if ((EFX_DOF_Strength <= 0.0 || EFX_DOF_Aperture <= 0.0 || EFX_DOF_MaxRadius <= 0.0
         || (EFX_DOF_NearBlur <= 0.0 && EFX_DOF_FarBlur <= 0.0))
        && !(debugMode >= 7 && debugMode <= 8))
        return 0.0;
    float focus = tex2Dlod(EFX_DOF_FocusSampler, float4(0.5, 0.5, 0.0, 0.0)).r;
    return float4(EFX_DOF_CoCRamp(EFX_SampleDepth(uv), focus), 0.0, 0.0, 1.0);
}

float4 EFX_DOF_NearLayerPS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    // Resolve shared quality and depth state for this half-resolution layer.
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW1 = EFX_Kernel_Texel(1);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_DOF_FrameCount);
    const int quality = EFX_Kernel_Quality(EFX_DOF_Quality, EFX_FWActive, (int)EFX_FW2.z, EFX_KERNEL_QUALITY);
    // Pass-through fast path: while the master Strength is zero the composite
    // fades the defocus out completely, so the layer kernels (tap gathers and
    // per-tap depth sampling) short-circuit to the no-coverage state. Only the
    // near/far layer debug views (7-8) consume the layer textures; the CoC,
    // classification and focus diagnostics (6, 9, 10) read composite-side
    // values and keep computing through the composite's own exemption, so
    // their strength-zero frames skip the gathers as well.
    const int debugMode = EFX_Kernel_Debug(EFX_DOF_Debug, EFX_FWActive, (int)EFX_FW2.a);
    const EFX_DepthState depthState = EFX_Kernel_DepthState(EFX_DOF_OverrideDepth, EFX_DOF_DepthLayer, EFX_DOF_DepthNear, EFX_DOF_DepthFar, EFX_DOF_DepthCull, EFX_DOF_DepthAvailable, EFX_FWActive, EFX_FW0, EFX_FW1);
    if (EFX_DOF_Strength <= 0.0 && !(debugMode >= 7 && debugMode <= 8))
        // Zero-contribution fast path: the layer content is provably never
        // consumed in this state (the composite's strength-0 fast path
        // returns before the layer fetches, and only the layer debug views
        // 7-8 read the layers - exempted above), so the pass writes the
        // neutral zero payload without the back-buffer fetch (one half-res
        // fetch per pixel saved in both layer passes).
        return 0.0.xxxx;
    // Unified depth-presence early-out (state.usable from the resolver
    // above): the Framework's content-validity verdict when active, otherwise
    // the local depth-availability fallback. Both paths reject unusable depth
    // before either half-resolution blur kernel is evaluated.
    if (!depthState.usable)
        return 0.0.xxxx;
    return EFX_DOF_FilterLayer(uv, true, quality, depthState, debugMode);
}

float4 EFX_DOF_FarLayerPS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    // Load the Framework control triplet before resolving quality, debug,
    // and the shared depth-contribution region for the far layer.
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW1 = EFX_Kernel_Texel(1);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_DOF_FrameCount);
    const int quality = EFX_Kernel_Quality(EFX_DOF_Quality, EFX_FWActive, (int)EFX_FW2.z, EFX_KERNEL_QUALITY);
    // Pass-through fast path (see the near layer pass; only the layer debug
    // views 7-8 need the kernel content at strength zero).
    const int debugMode = EFX_Kernel_Debug(EFX_DOF_Debug, EFX_FWActive, (int)EFX_FW2.a);
    const EFX_DepthState depthState = EFX_Kernel_DepthState(EFX_DOF_OverrideDepth, EFX_DOF_DepthLayer, EFX_DOF_DepthNear, EFX_DOF_DepthFar, EFX_DOF_DepthCull, EFX_DOF_DepthAvailable, EFX_FWActive, EFX_FW0, EFX_FW1);
    if (EFX_DOF_Strength <= 0.0 && !(debugMode >= 7 && debugMode <= 8))
        return 0.0.xxxx; // zero-contribution fast path (see the near layer pass)
    // Unified depth-presence early-out (state.usable, see the near layer).
    if (!depthState.usable)
        return 0.0.xxxx;
    return EFX_DOF_FilterLayer(uv, false, quality, depthState, debugMode);
}

// ---------------------------------------------------------------------------
// Focus system. One persistent one-texel state (r = resolved focus depth,
// g = frame tag, b = raw target depth, a = epoch tag) validated with the
// shared frame/epoch tagging, so a cleared or stale store can never read as
// current. Autofocus averages a 9-point near-biased depth ring around the
// active target; Focus smoothing is a frame-rate-independent one-pole filter
// on the shared frametime source.
// ---------------------------------------------------------------------------
// Pixel -> UV conversion for the mouse-driven focus target. The runtime
// reports whole-window pixel coordinates, so the texel-center convention adds
// the half-texel offset (consistent with EFX_ClampUV's clamped fetches);
// saturate also folds the runtime's off-window (-1,-1) report to the top-left
// corner instead of wrapping.
float2 EFX_DOF_MouseUV()
{
    return saturate((EFX_DOF_MousePoint + 0.5) * ReShade::PixelSize);
}

float EFX_DOF_AutofocusDepth(float2 target)
{
    float2 spread = float2(saturate(EFX_DOF_AutofocusSpread), 0.0);
    // True 2D diagonal: spread.y is 0 (horizontal-only for the axial taps), so
    // `spread * 0.707` would also have y=0 and collapse d5==d7, d6==d8 into
    // duplicate closer-axis samples (a 7-point "+" instead of the documented
    // 9-point ring). float2(spread.x, spread.x) constructs the true diagonal
    // magnitude so NE/SW/SE/NW are all distinct. Default AutofocusSpread is
    // unaffected; Autofocus is off by default, so the shipped frame is
    // bit-identical.
    float2 diag = float2(spread.x, spread.x) * 0.70710678;
    // Zero-spread collapse: at Autofocus Spread 0 (the documented "samples
    // exactly the target point") every ring offset is (0,0), so d1..d8 read
    // the identical texel as d0 - one fetch feeds all nine taps (each holds
    // the exact value its fetch returned; the weighted-mean math below is
    // untouched and keeps its exact per-tap weights).
    const bool ringCollapsed = spread.x <= 0.0;
    float d0 = EFX_SampleDepth(target);
    float d1 = ringCollapsed ? d0 : EFX_SampleDepth(target + spread);
    float d2 = ringCollapsed ? d0 : EFX_SampleDepth(target - spread);
    float d3 = ringCollapsed ? d0 : EFX_SampleDepth(target + spread.yx);
    float d4 = ringCollapsed ? d0 : EFX_SampleDepth(target - spread.yx);
    float d5 = ringCollapsed ? d0 : EFX_SampleDepth(target + diag);
    float d6 = ringCollapsed ? d0 : EFX_SampleDepth(target - diag);
    float d7 = ringCollapsed ? d0 : EFX_SampleDepth(target + float2(diag.x, -diag.y));
    float d8 = ringCollapsed ? d0 : EFX_SampleDepth(target + float2(-diag.x, diag.y));
    // Near-biased inverse-depth weighting (viewfinder behavior: lock onto the
    // closest subject inside the spread ring), center weight 4, axial 1,
    // diagonal 0.5.
    float w0 = 4.0 / (0.05 + d0);
    float w1 = 1.0 / (0.05 + d1);
    float w2 = 1.0 / (0.05 + d2);
    float w3 = 1.0 / (0.05 + d3);
    float w4 = 1.0 / (0.05 + d4);
    float w5 = 0.5 / (0.05 + d5);
    float w6 = 0.5 / (0.05 + d6);
    float w7 = 0.5 / (0.05 + d7);
    float w8 = 0.5 / (0.05 + d8);
    float weightSum = w0 + w1 + w2 + w3 + w4 + w5 + w6 + w7 + w8;
    return (d0 * w0 + d1 * w1 + d2 * w2 + d3 * w3 + d4 * w4 + d5 * w5 + d6 * w6 + d7 * w7 + d8 * w8) / max(weightSum, EFX_EPSILON);
}

float4 EFX_DOF_FocusSolvePS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float4 store = tex2Dlod(EFX_DOF_FocusStoreSampler, float4(0.5, 0.5, 0.0, 0.0));
    float prevFocus = saturate(store.r);
    // The epoch check accepts the current frame's epoch OR the previous
    // frame's: the store is written at frame N-1 with epoch(N-1), which
    // differs from epoch(N) exactly on the tag-period wrap frame (once per
    // 2047 frames, ~34 s at 60 fps). Without the second acceptance the focus
    // snapped for that single frame. Tag and epoch jointly guard staleness:
    // the exact per-frame tag check alone rejects every store younger than
    // one tag period, and the epoch term extends the rejection to every
    // store younger than the ~2047^2-frame combined period.
    bool hasHistory = EFX_DOF_FrameCount > 0
        && abs(store.g - EFX_FrameTag(EFX_PreviousFrameIndex(EFX_DOF_FrameCount))) < 0.25
        && (abs(store.a - EFX_FrameEpoch(EFX_DOF_FrameCount)) < 0.25
            || abs(store.a - EFX_FrameEpoch(EFX_PreviousFrameIndex(EFX_DOF_FrameCount))) < 0.25);

    // Usable depth follows the suite-wide definition (the same verdict the
    // layer and composite passes consume): the effect's own bufready_depth
    // availability AND the framework's depth-presence verdict. Framework-
    // detected degenerate content (menus, cinematics) therefore holds the
    // previous focus here exactly like an absent depth buffer - without
    // these two 1x1 control-texel fetches (free in this 1x1 pass) the
    // autofocus ring would keep tracking the degenerate plane and the
    // documented no-snap hold could not engage on return to usable depth.
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW1 = EFX_Kernel_Texel(1);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_DOF_FrameCount);

    // Raw target: autofocus ring (target point or mouse position) while
    // enabled and depth is usable; manual Focus distance otherwise; hold the
    // previous focus while no usable depth exists (menus, cinematics).
    float rawTarget = EFX_DOF_FocusDepth;
    if (EFX_Kernel_DepthUsable(EFX_DOF_DepthAvailable, EFX_FWActive, EFX_FW1))
    {
        if (EFX_DOF_Autofocus)
        {
            float2 target = EFX_DOF_MouseFocus ? EFX_DOF_MouseUV() : saturate(EFX_DOF_AutofocusTarget);
            rawTarget = EFX_DOF_AutofocusDepth(target);
            // Off-window, the runtime reports (-1,-1) and the clamped UV would
            // rack focus to the top-left texel. Hold the last validated target
            // (store.b) instead, or the autofocus target before one exists.
            [branch] if (EFX_DOF_MouseFocus && all(EFX_DOF_MousePoint < 0.0))
                rawTarget = (hasHistory && store.b > 0.0) ? store.b : EFX_DOF_AutofocusDepth(saturate(EFX_DOF_AutofocusTarget));
        }
    }
    else
    {
        rawTarget = hasHistory ? prevFocus : EFX_DOF_FocusDepth;
    }

    float focus = rawTarget;
    if (hasHistory && EFX_DOF_FocusSmoothing > 0.0)
    {
        float rate = lerp(30.0, 1.5, saturate(EFX_DOF_FocusSmoothing));
        float blend = 1.0 - exp(-rate * max(EFX_DOF_FrameTime, 1.0) * 0.001);
        // Smooth focus in reciprocal-depth (diopter) space for more
        // even transitions through distant depths. Clamp the reciprocal
        // inputs away from zero, then return to normalized depth.
        focus = saturate(rcp(lerp(rcp(max(prevFocus, 1.0e-4)), rcp(max(rawTarget, 1.0e-4)), blend)));
    }
    return float4(saturate(focus), EFX_FrameTag(EFX_DOF_FrameCount), rawTarget, EFX_FrameEpoch(EFX_DOF_FrameCount));
}

float4 EFX_DOF_FocusStorePS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    return tex2Dlod(EFX_DOF_FocusSampler, float4(0.5, 0.5, 0.0, 0.0));
}

// Focus Target & Depth diagnostic: dimmed linearized depth, the resolved
// focal band tinted green, the active focus target marked with a magenta
// crosshair. The band resolves the per-field range (NearRange/FarRange
// overrides, falling back to FocusRange) the same way EFX_DOF_CoCRamp does,
// so the green band mirrors the actual focal extent the composite uses -
// asymmetric per-field overrides visualize correctly here, not just in the
// ramp.
float4 EFX_DOF_FocusDebug(float2 uv, float focus, float depth)
{
    float delta = depth - focus;
    float range = EFX_DOF_FocalRange(delta);
    float band = 1.0 - saturate(abs(delta) / range);
    float3 view = depth.xxx * 0.45 + float3(0.0, 0.55, 0.0) * band;
    float2 target = (EFX_DOF_Autofocus && EFX_DOF_MouseFocus) ? EFX_DOF_MouseUV()
                  : (EFX_DOF_Autofocus ? saturate(EFX_DOF_AutofocusTarget) : float2(-1.0, -1.0));
    if (target.x >= 0.0)
    {
        float2 dpx = abs(uv - target) / ReShade::PixelSize;
        view = lerp(view, float3(1.0, 0.0, 1.0), ((dpx.x < 1.5 || dpx.y < 1.5) ? 1.0 : 0.0) * 0.85);
    }
    return float4(view, 1.0);
}

// ---------------------------------------------------------------------------
// Tailored chromatic-aberration helpers per DoF implementation.
//
// The shared framework CA (EFX_CA_Fringe) applies a radially-symmetric
// displacement about the screen center. Real cinema lenses show an
// implementation-specific fringe response: the cheap Fast Defocus carries a
// minimal low-cost fringe, FG/BG Separated keeps the standard far-field
// fringe, Polygonal Bokeh raises its fringe with the circle of confusion
// (the defocus rim), Anamorphic Bokeh stretches its fringe along the
// horizontal squeeze axis (the cylindrical-element direction, the same axis
// as the classic horizontal "blue streak" of anamorphic flares), and the
// thin-lens Physically-based Bokeh inherits its physical radial falloff from
// the per-pixel CoC.
//
// The tailored strength multiplier (implCaMult) is computed inline at the CA
// resolve site below; only the Anamorphic Bokeh requires a dedicated helper
// (its directional horizontal stretch cannot be expressed through the shared
// radial CA function). plainSource is the caller's already-fetched
// un-displaced back-buffer sample at uv (EFX_SampleColor(uv).rgb); the green
// channel reuses it (the framework CA precedent, one back-buffer fetch saved).
// All sampling stays tex2Dlod-based (the shared no-implicit-derivative policy).
// ---------------------------------------------------------------------------

// Anamorphic Bokeh additive streak enhancement: a horizontal-only chromatic
// displacement matching the anamorphic squeeze direction, STACKED ON TOP of
// whichever CA implementation the Implementation selector resolves (the base
// fringe itself always routes through the shared EFX_CA_Fringe; see the
// composite routing). Real anamorphic lenses use cylindrical elements that
// compress the focal plane along the horizontal axis, so their chromatic
// fringe is stretched along the same axis (the classic horizontal "blue
// streak" of anamorphic flares is the most visible expression of the same
// anisotropy). The helper applies a horizontal-only RGB Shift-style
// displacement using the resolved strength/spread settings, stretched by the
// anamorphicStretch factor along x. Zero strength returns an exact
// zero delta without evaluating displaced samples.
float3 EFX_DOF_AnamorphicFringe(float3 plainSource, float2 uv, float strength,
                                float spread, float anamorphicStretch)
{
    const float s = saturate(strength);
    float3 result = 0.0.xxx;
    if (!(s <= 0.0))
    {
        const float sp = max(spread, 0.0);
        const float dx = s * 0.05 * sp * anamorphicStretch;
        float3 c;
        c.r = tex2Dlod(ReShade::BackBuffer, float4(EFX_ClampUV(uv + float2(dx, 0.0)), 0.0, 0.0))[0];
        c.g = plainSource.g;
        c.b = tex2Dlod(ReShade::BackBuffer, float4(EFX_ClampUV(uv - float2(dx, 0.0)), 0.0, 0.0))[2];
        result = c - plainSource;
    }
    return result;
}

// ---------------------------------------------------------------------------
// Composite: full framework control resolution (each per-system Override
// toggle routes that system to this effect's own uniforms; otherwise the
// globals published by the "EchelonFX | Framework" effect apply; a disabled
// framework falls back to the shipped EchelonFX defaults), near/far
// compositing per implementation, shared depth-range gate, shared blending
// and chromatic-aberration stage, the shared Debanding & Dithering stage
// and the shared debug compositor. The composite already holds the pixel's
// linearized depth for the circle-of-confusion model, so the depth gate runs
// through its pre-sampled-depth form instead of re-fetching the same texel.
// ---------------------------------------------------------------------------
float4 EFX_DOF_CompositePS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float4 src = EFX_SampleColor(uv);
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW1 = EFX_Kernel_Texel(1);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_DOF_FrameCount);
    int debugMode = EFX_Kernel_Debug(EFX_DOF_Debug, EFX_FWActive, (int)EFX_FW2.a);
    // Screenshot guard (the shared EFX_DebugOutput contract applied to this
    // effect's own early-return diagnostic paths): while ReShade captures a
    // screenshot, every diagnostic view (2 and above) collapses to Normal for
    // this frame, so no diagnostic can leak into a screenshot through the
    // effect-specific early returns or the shared DD previews. The capture
    // state is fetched once and handed to every debug compositor call below
    // (the cached form skips the wrapper's second fetch); with the framework
    // inactive the guard is inert.
    float4 fw9 = float4(1.0, 0.0, 0.5, 0.0);
    [branch] if (debugMode >= 2 && EFX_FWActive)
    {
        fw9 = EFX_Kernel_Texel(9);
        if (fw9.w > 0.5)
            debugMode = 0;
    }
    const int blendMode = EFX_Kernel_PickI(EFX_DOF_OverrideBlend, EFX_DOF_Blend, EFX_FWActive, (int)EFX_FW2.x, EFX_KERNEL_BLEND_MODE);
    const float opacity = EFX_Kernel_PickF(EFX_DOF_OverrideBlend, EFX_DOF_Opacity, EFX_FWActive, EFX_FW2.y, EFX_KERNEL_OPACITY);
    const EFX_DepthState depthState = EFX_Kernel_DepthState(EFX_DOF_OverrideDepth, EFX_DOF_DepthLayer, EFX_DOF_DepthNear, EFX_DOF_DepthFar, EFX_DOF_DepthCull, EFX_DOF_DepthAvailable, EFX_FWActive, EFX_FW0, EFX_FW1);
    // Pass-through fast path: with the master Strength at zero the raw layer
    // is exactly the source (every defocus contribution is strength-scaled),
    // so the composite output is exactly the untouched source in every blend
    // mode regardless of the region factor (zero here) - the focus fetch,
    // both layer fetches, the depth fetch, the circle-of-confusion model and
    // the CA fringe are skipped. The effect-specific diagnostics 6-10 keep
    // their full computation; the shared debug views and the Debanding &
    // Dithering diagnostics stay available through the shared contract.
    // Early-Bypass: present — Strength <= 0 (and not in a debug view 6-10
    // that needs the kernel content for tuning) skips the focus fetch, the
    // CoC model, both half-resolution layer fetches, the chain depth fetch
    // and the CA fringe computation (bit-identical fast path to the source;
    // the CoC and the near/far layer passes mirror the same Strength gate at
    // their own entry points). Lazy state resolution: the fast paths below
    // return before the CA / Debanding & Dithering / Film Grain control
    // texels (3, 4, 5, 10, 11) are ever fetched - those resolutions moved
    // below the early-outs, so a strength-zero frame pays only the texel
    // 0/1/2 trio the fast paths actually consume (the DD diagnostic preview
    // resolves its own state on demand inside its debug-only branch).
    if (EFX_DOF_Strength <= 0.0 && !(debugMode >= 6 && debugMode <= 10))
    {
        float4 finalColor = EFX_CompositeMasked(src, src, blendMode, opacity, 0.0, 0.0.xxx);
        // Strength-0 bypass: the effect has no active regions, so the local
        // Debanding & Dithering stage is inert - with Override Debanding &
        // Dithering enabled the region-restricted systems have nowhere to land
        // and are skipped entirely. With the override OFF the framework's
        // full-screen DebandDither pass has already covered the frame exactly
        // once before any EchelonFX effect runs, so the composite passes through
        // untouched here and the shared settings are never applied a second
        // time. Only the shared diagnostic views 11-13 keep their on-demand
        // preview through the kernel call below, in both override states.
        if (debugMode >= 11 && debugMode <= 13)
        {
            // On-demand DD state (bit-identical lazy form): the resolver is a
            // pure function of the override uniforms and texels 4/5, so
            // resolving it inside the diagnostic branch - instead of at the
            // composite head - leaves the strength-zero frame free of the two
            // control-texel fetches on the (overwhelmingly common) non-debug
            // path while producing the exact same state the preview consumed
            // before.
            const bool ddGlobalPreview = !EFX_DOF_OverrideDD && EFX_FWActive;
            // Under the override, texel 4 stays reachable while the local
            // Sampling Quality is Global: the resolver's two-hop reads the
            // framework's sampling tier from texel 4.w in that combination,
            // so zeroing it would silently demote the local Global entry to
            // the Performance tier. Texel 5 is never consumed under the
            // override (every texel-5 field routes to the local controls).
            const bool ddLocalGlobalSampling = EFX_DOF_OverrideDD && EFX_FWActive
                && clamp(EFX_DOF_DebandSampling, 0, EFX_QUALITY_GLOBAL) == EFX_QUALITY_GLOBAL;
            float4 EFX_FW4DD = (ddGlobalPreview || ddLocalGlobalSampling)
                             ? EFX_Kernel_Texel(4) : float4(0.0, 0.0, 0.0, 0.0);
            float4 EFX_FW5DD = ddGlobalPreview ? EFX_Kernel_Texel(5) : float4(0.0, 0.0, 0.0, 0.0);
            const EFX_DebandDitherState ddState = EFX_Kernel_DebandDitherState(EFX_DOF_OverrideDD, EFX_DOF_DebandMode, EFX_DOF_DebandStrength, EFX_DOF_DebandThreshold, EFX_DOF_DebandSampling, EFX_DOF_DitherMode, EFX_DOF_DitherStrength, EFX_DOF_OutputBitDepth, EFX_FWActive, EFX_FW4DD, EFX_FW5DD, (int)EFX_FW2.z);
            finalColor = EFX_Kernel_DebandDither(finalColor, uv, pos.xy, ddState, debugMode, 11);
        }
        return EFX_DebugOutputCached(src, src, finalColor, debugMode, 0.0.xxx, uv, EFX_FWActive,
                                     depthState.layer, depthState.nearBound, depthState.farBound,
                                     depthState.cull, depthState.usable, fw9);
    }
    if (!depthState.usable)
    {
        // Debug modes 7-10 are field/focus-specific and bypass the common 0-6
        // debug contract, so return an explicit unavailable marker for them.
        if (debugMode >= 7 && debugMode <= 10) return float4(1.0, 0.0, 1.0, 1.0);
        // Depth-unavailable pass-through: the composite output is the source
        // itself (the zero region keeps every blend mode at the untouched
        // frame), routed through the shared Debanding & Dithering stage
        // exactly like every other composite output - except the effect
        // diagnostic 6, which never renders the composite (the documented
        // exemption policy).
        float4 passColor = EFX_CompositeMasked(src, src, blendMode, opacity, 0.0, 0.0.xxx);
        // Depth-unavailable passthrough: the effect contributes nothing, so the
        // local Debanding & Dithering stage is inert - with Override Debanding &
        // Dithering enabled the region-restricted systems have nowhere to land
        // and are skipped entirely. With the override OFF the framework's
        // full-screen DebandDither pass has already covered the frame exactly
        // once before any EchelonFX effect runs, so the composite passes through
        // untouched here and the shared settings are never applied a second
        // time. Only the shared diagnostic views 11-13 keep their on-demand
        // preview through the kernel call below, in both override states (the
        // effect diagnostic 6 keeps its documented exemption: it never renders
        // the composite, and 6 falls outside the shared-view window below).
        if (debugMode >= 11 && debugMode <= 13)
        {
            // On-demand DD state (the same lazy form as the strength-zero
            // path above: texels 4/5 fetched only inside the diagnostic
            // branch, bit-identical state).
            const bool ddGlobalPreview = !EFX_DOF_OverrideDD && EFX_FWActive;
            // Under the override, texel 4 stays reachable while the local
            // Sampling Quality is Global: the resolver's two-hop reads the
            // framework's sampling tier from texel 4.w in that combination,
            // so zeroing it would silently demote the local Global entry to
            // the Performance tier. Texel 5 is never consumed under the
            // override (every texel-5 field routes to the local controls).
            const bool ddLocalGlobalSampling = EFX_DOF_OverrideDD && EFX_FWActive
                && clamp(EFX_DOF_DebandSampling, 0, EFX_QUALITY_GLOBAL) == EFX_QUALITY_GLOBAL;
            float4 EFX_FW4DD = (ddGlobalPreview || ddLocalGlobalSampling)
                             ? EFX_Kernel_Texel(4) : float4(0.0, 0.0, 0.0, 0.0);
            float4 EFX_FW5DD = ddGlobalPreview ? EFX_Kernel_Texel(5) : float4(0.0, 0.0, 0.0, 0.0);
            const EFX_DebandDitherState ddState = EFX_Kernel_DebandDitherState(EFX_DOF_OverrideDD, EFX_DOF_DebandMode, EFX_DOF_DebandStrength, EFX_DOF_DebandThreshold, EFX_DOF_DebandSampling, EFX_DOF_DitherMode, EFX_DOF_DitherStrength, EFX_DOF_OutputBitDepth, EFX_FWActive, EFX_FW4DD, EFX_FW5DD, (int)EFX_FW2.z);
            passColor = EFX_Kernel_DebandDither(passColor, uv, pos.xy, ddState, debugMode, 11);
        }
        return EFX_DebugOutputCached(src, src, passColor, debugMode, float3(1.0, 0.0, 1.0), uv, EFX_FWActive,
                                     depthState.layer, depthState.nearBound, depthState.farBound,
                                     depthState.cull, depthState.usable, fw9);
    }

    // Resolve local CA only while its override is enabled. When the override
    // is off, the Framework has already applied global full-screen CA, so
    // this effect must not add a second fringe.
    const int caMode = EFX_DOF_OverrideCA ? clamp(EFX_DOF_CA, 0, 5) : 0;
    const float caStrength = EFX_DOF_OverrideCA ? saturate(EFX_DOF_CAStrength) : 0.0;
    const float caSpread = EFX_DOF_OverrideCA ? max(EFX_DOF_CASpread, 0.0) : 0.0;
    // Global DD controls: with the local override off they feed only the
    // Framework diagnostic preview (normal output inherits the Framework's
    // already-applied full-screen pass). Texel 4 is needed for that preview
    // AND under the override while the local Sampling Quality is Global (the
    // resolver's two-hop reads the framework's sampling tier from texel 4.w
    // in that combination). Texel 5 is never consumed under the override
    // (every texel-5 field routes to the local controls through PickI/PickF).
    const bool ddLocalGlobalSampling = EFX_DOF_OverrideDD && EFX_FWActive
        && clamp(EFX_DOF_DebandSampling, 0, EFX_QUALITY_GLOBAL) == EFX_QUALITY_GLOBAL;
    const bool ddNeeded = EFX_FWActive
        && ((!EFX_DOF_OverrideDD && (debugMode >= 11 && debugMode <= 13))
            || ddLocalGlobalSampling);
    float4 EFX_FW4 = ddNeeded ? EFX_Kernel_Texel(4) : float4(0.0, 0.0, 0.0, 0.0);
    float4 EFX_FW5 = (ddNeeded && !EFX_DOF_OverrideDD)
                   ? EFX_Kernel_Texel(5) : float4(0.0, 0.0, 0.0, 0.0);
    // The Debanding & Dithering resolver intentionally receives the RAW
    // framework quality texel value ((int)EFX_FW2.z), not a locally resolved
    // quality: the resolver performs the documented two-hop Sampling-quality
    // resolution itself. Do not substitute a resolved quality here.
    const EFX_DebandDitherState ddState = EFX_Kernel_DebandDitherState(EFX_DOF_OverrideDD, EFX_DOF_DebandMode, EFX_DOF_DebandStrength, EFX_DOF_DebandThreshold, EFX_DOF_DebandSampling, EFX_DOF_DitherMode, EFX_DOF_DitherStrength, EFX_DOF_OutputBitDepth, EFX_FWActive, EFX_FW4, EFX_FW5, (int)EFX_FW2.z);
    // Lazy grain texels: provably dead in BOTH override states - with
    // Override Film Grain ON, EFX_Kernel_GrainState resolves every field
    // from the local sliders (EFX_Kernel_PickI/PickF with useLocal=true
    // never reads the texel arguments); with the override OFF,
    // EFX_Kernel_FilmGrainDelta returns the zero delta before reading the
    // state (and the state is this effect's only consumer of the texels), so
    // the fetched values never reach the output either way. Passing zeros
    // unconditionally is bit-identical and saves two control-texture fetches
    // per pixel in the override-off (default) configuration.
    float4 EFX_FW10 = 0.0.xxxx;
    float4 EFX_FW11 = 0.0.xxxx;
    const EFX_GrainState grainState = EFX_Kernel_GrainState(EFX_DOF_OverrideGrain, EFX_DOF_Grain, EFX_DOF_GrainAmount, EFX_DOF_GrainSize,
                                                            EFX_DOF_GrainAnchor, EFX_DOF_GrainShadowReach, EFX_DOF_GrainHighlightReach,
                                                            EFX_DOF_GrainDecorrelation, EFX_DOF_GrainAnimationSpeed, EFX_FWActive, EFX_FW10, EFX_FW11);

    float focus = tex2Dlod(EFX_DOF_FocusSampler, float4(0.5, 0.5, 0.0, 0.0)).r;
    float depth = EFX_SampleDepth(uv);
    float signedCoC = depth - focus;
    float coc = EFX_DOF_CoCRamp(depth, focus);
    // EFX_DOF_CoCRamp already applies the shared ramp shaping for
    // every implementation. Fast Defocus keeps the composite's circle-of-
    // confusion gate in sync with the layer passes.
    float nearW = EFX_DOF_NearGate(signedCoC);
    float cocGate = smoothstep(0.01, 0.20, coc);
    float4 nearLayer = 0.0.xxxx;
    float4 farLayer = 0.0.xxxx;
    [branch] if (cocGate > 0.0 || (debugMode >= 7 && debugMode <= 9))
    {
        // Fetch a layer only when its value survives the substitution below:
        // a field pass whose multiplier is 0 writes zeros that the
        // composite replaces with the sharp source, so fetching them is a
        // wasted read (the layer debug views keep the raw pass output).
        const bool layerDebug = (debugMode >= 7 && debugMode <= 9);
        const bool nearLayerUsed = EFX_DOF_NearBlur > 0.0 || layerDebug;
        const bool farLayerUsed = EFX_DOF_FarBlur > 0.0 || layerDebug
            || (EFX_DOF_Implementation != 0 && EFX_DOF_ForegroundHoleFill > 0.0 && EFX_DOF_NearBlur > 0.0);
        if (nearLayerUsed)
            nearLayer = tex2Dlod(EFX_DOF_NearLayerSampler, float4(EFX_ClampUV(uv), 0.0, 0.0));
        if (farLayerUsed)
            farLayer = tex2Dlod(EFX_DOF_FarLayerSampler, float4(EFX_ClampUV(uv), 0.0, 0.0));
    }
    // A field pass whose multiplier is 0 (the far layer also without a
    // requested hole fill) writes (0,0,0,0). Substitute the sharp source there
    // so the soft pick fades toward the live layer instead of toward black,
    // which darkened the near/far feather band. The layer debug views keep
    // the raw pass output.
    if (debugMode < 7 || debugMode > 9)
    {
        if (EFX_DOF_NearBlur <= 0.0)
            nearLayer = float4(src.rgb, 0.0);
        if (EFX_DOF_FarBlur <= 0.0
            && !(EFX_DOF_Implementation != 0 && EFX_DOF_ForegroundHoleFill > 0.0 && EFX_DOF_NearBlur > 0.0))
            farLayer = float4(src.rgb, 0.0);
    }

    // Effect-specific diagnostics 7-10 return right after their dependencies
    // (the layer textures, the near/far classification, the focus and depth)
    // are available - before the implementation branches, the raw layer, the
    // CA fringe, the region gate and the composite blend. The work between
    // here and the shared debug compositor never reaches these views, so it
    // is skipped (the documented exemption policy; the DD debug base is 11).
    if (debugMode == 7) return float4(nearLayer.rgb, 1.0);
    if (debugMode == 8) return float4(farLayer.rgb, 1.0);
    if (debugMode == 9) return float4(nearW, 1.0 - nearW, 0.0, 1.0);
    if (debugMode == 10) return EFX_DOF_FocusDebug(uv, focus, depth);

    // Tier 2 wiring: the edge-aware joint-bilateral layer lift (opt-in, the
    // shared EFX_BilateralUpsample core). The half-resolution layer colors
    // lift against the receiver's already-fetched full-resolution depth; the
    // layer alpha (coverage) keeps its bilinear lift. Applied after the
    // layer diagnostics so views 7/8 keep rendering the stored layers.
    // Gated on the pixel's own layer gates: where cocGate or coverage is 0
    // the lifted colors are provably discarded by the composite lerp below,
    // so the 16 coarse fetches (8 layer + 8 depth) fold out of the dead
    // regions. The coarse texel size is the exact reciprocal of the layer
    // targets' ceil-half dimensions (2.0 * PixelSize was exact only at even
    // resolutions; at odd sizes it misaligned the coarse-texel lattice).
    if (EFX_DOF_EdgeAwareLift && cocGate > 0.0)
    {
        float2 liftTexel = rcp(float2((BUFFER_WIDTH + 1) / 2, (BUFFER_HEIGHT + 1) / 2));
        // Lift only a layer that carries a field: a zero-multiplier pass holds
        // zeros, which the substitution above replaced with the sharp source.
        const bool farFillActive = EFX_DOF_Implementation != 0
            && EFX_DOF_ForegroundHoleFill > 0.0 && EFX_DOF_NearBlur > 0.0;
        if (EFX_DOF_NearBlur > 0.0)
            nearLayer.rgb = EFX_BilateralUpsample(uv, depth, EFX_DOF_NearLayerSampler, liftTexel, EFX_DOF_LiftDepthThreshold);
        if (EFX_DOF_FarBlur > 0.0 || farFillActive)
            farLayer.rgb = EFX_BilateralUpsample(uv, depth, EFX_DOF_FarLayerSampler, liftTexel, EFX_DOF_LiftDepthThreshold);
    }

    float3 defocused;
    float coverage;
    // The far-layer pass is a fill source only in the fully-near region. At
    // zero amount it must remain the original zero-coverage/source fallback;
    // outside this region it remains the ordinary far-field gather.
    const float nearFillWeight = smoothstep(0.998, 1.0, nearW);
    const bool holeFillActive = EFX_DOF_Implementation != 0
        && EFX_DOF_ForegroundHoleFill > 0.0
        && EFX_DOF_NearBlur > 0.0
        && nearW >= 0.998;
    if (EFX_DOF_Implementation == 1)
    {
        // Foreground/background separation composites the far blur over the
        // source first, then alpha-composites the near blur over that result.
        // This preserves foreground occlusion: near blur covers far blur.
        // `baseColor` avoids the HLSL-reserved identifier `base`, which FXC
        // rejects even though ReShade's parser accepts it.
        const float farFillScale = holeFillActive
            ? saturate(EFX_DOF_ForegroundHoleFill) * nearFillWeight
            : 1.0;
        const float farCoverage = farLayer.a * farFillScale;
        float3 baseColor = lerp(src.rgb, farLayer.rgb, saturate(cocGate * farCoverage));
        float nearAlpha = saturate(nearLayer.a * nearW * cocGate);
        defocused = lerp(baseColor, nearLayer.rgb, nearAlpha);
        coverage = holeFillActive
            ? saturate(farCoverage + nearLayer.a * nearW * (1.0 - farCoverage))
            : saturate(max(farLayer.a * (1.0 - nearW), nearLayer.a * nearW));
    }
    else if (holeFillActive)
    {
        // When enabled, compose the reconstructed far background beneath the
        // foreground layer. This branch is unreachable at the zero default,
        // where the original symmetric layer pick below remains unchanged.
        const float fillCoverage = saturate(
            farLayer.a * saturate(EFX_DOF_ForegroundHoleFill) * nearFillWeight);
        const float fillAlpha = saturate(cocGate * fillCoverage);
        const float nearAlpha = saturate(nearLayer.a * nearW * cocGate);
        const float3 baseColor = lerp(src.rgb, farLayer.rgb, fillAlpha);
        defocused = lerp(baseColor, nearLayer.rgb, nearAlpha);
        coverage = saturate(fillCoverage + nearLayer.a * nearW * (1.0 - fillCoverage));
    }
    else
    {
        // The original symmetric pick is preserved exactly unless opt-in
        // foreground hole fill is active.
        float3 layerColor = lerp(farLayer.rgb, nearLayer.rgb, nearW);
        coverage = lerp(farLayer.a, nearLayer.a, nearW);
        defocused = lerp(src.rgb, layerColor, saturate(cocGate * coverage));
    }
    float4 raw = float4(lerp(src.rgb, defocused, saturate(EFX_DOF_Strength)), src.a);

    // Depth/effect-aware composite: artistic blend modes activate only inside
    // the blurred region (circle-of-confusion gate x layer coverage), further
    // narrowed by the user-selected depth range. The chromatic-aberration
    // fringe is the shared compositing-stage signal; it never touches the
    // focus system, the circle-of-confusion generation or the classification.
    // The fringe lands ONLY where the depth of field is actually utilized:
    // the fringe gate folds the focus system's circle-of-confusion response,
    // the layer coverage and the active field's blur multiplier (Near-Field
    // Blur / Far-Field Blur - a resting near field carries no fringe) into
    // the shared depth-range band, so in-focus regions and disabled fields
    // carry no chromatic aberration. The displaced-source fetch is skipped
    // entirely wherever the gated value is provably zero, and the
    // diagnostics 6-10 (which never render the composite) skip it as well -
    // the same exemption policy the Debanding & Dithering stage below applies.
    // (The shared compositor multiplies the fringe by the region factor once
    // more, so the band's soft feather narrows slightly at its very edge -
    // strictly inside-band fringing, the documented intent.)
    float fieldBlur = lerp(saturate(EFX_DOF_FarBlur), saturate(EFX_DOF_NearBlur), nearW);
    // Strength is the master mix: the fringe, grain and deband scope follow
    // it exactly as the blur does (1 keeps the unscaled gate).
    const float defocusGate = saturate(cocGate * coverage * fieldBlur * saturate(EFX_DOF_Strength));
    const float depthRegion = EFX_Kernel_DepthGateD(depth, depthState, 1.0);
    const float fringeGate = depthRegion * defocusGate;
    // Defocus presence is shared by local post-process overrides and artistic
    // compositing. The raw layer already contains its CoC/coverage fade, so
    // presence is used only where an explicit active-region mask is required.
    const float dofPresence = saturate(defocusGate * 4.0);
    // Normal blending has no presence term in the compositor region, so its
    // fringe receives the defocus gate here. Artistic modes already include
    // DoF presence in that region; applying it here as well would square the
    // partial-coverage fade. Keep the extra depth feather from fringeGate.
    const float fringeCompositeScale = depthRegion * ((blendMode == 0) ? defocusGate : 1.0);
    // Local DoF fringe is active only when Override CA is enabled. Its
    // strength follows circle-of-confusion magnitude, while `caGate` below
    // restricts it to defocused pixels in the selected depth region.
    // With Override CA disabled, the Framework owns full-screen CA and this
    // effect contributes no additional fringe.
    //
    // Tailored CA per DoF implementation (the multiplier applies only while
    // OverrideCA is on - the framework CA path is unchanged when off):
    //   Fast Defocus (0): CA * 0.5 - minimal low-cost radial shift on the
    //     cheap mode (the cheapest implementation carries the cheapest fringe).
    //   FG/BG Separated (1): standard-strength CA; the shared gate confines
    //     the fringe to the far field for every implementation, so near-field
    //     blur is never fringed.
    //   Soft CoC (2): standard CA at the defocus edges (the baseline).
    //   Polygonal Bokeh (3): CA * 1.2 with the Blade Edge Gain ramped by the
    //     circle of confusion, so the fringe strengthens toward the defocus
    //     rim (the cocGate x coverage x fieldBlur gate confines it there).
    //   Anamorphic Bokeh (4): directional CA stretched horizontally to match
    //     the anamorphic squeeze direction; the EFX_DOF_AnamorphicFringe
    //     helper applies a horizontal-only displacement (the cylindrical-
    //     element axis). The multiplier stays 1.0 (the stretch is the
    //     tailoring, not a magnitude boost).
    //   Physically-based Bokeh (5): standard CA strength with physical radial
    //     falloff (the per-pixel coc is the thin-lens form with near-heavy/
    //     far-light asymmetry from EFX_DOF_CoCRampPhysical, so the CA inherits
    //     the physical radial response automatically through the coc scaling).
    // The CA always scales with the CoC (more defocus = more fringe).
    float implCaMult = 1.0;
    if (EFX_DOF_Implementation == 0) implCaMult = 0.5;
    // Polygonal Bokeh uses a 1.2x baseline and ramps the Blade Edge Gain
    // with CoC, concentrating additional fringe toward the aperture edge.
    else if (EFX_DOF_Implementation == 3) implCaMult = 1.2 * lerp(1.0, 1.0 + EFX_DOF_CABladeEdgeGain, saturate(coc));
    else if (EFX_DOF_Implementation == 5)
    {
        // Physically-based Bokeh adds a smooth CoC-edge gain. A value of 1.0
        // leaves the baseline fringe unchanged; larger values increase the
        // local CA multiplier toward the outer defocus region.
        float cocEdge = smoothstep(0.3, 0.8, saturate(coc));
        implCaMult = 1.0 + cocEdge * (EFX_DOF_CARadialPower - 1.0);
    }
    // Soft Circle of Confusion and Anamorphic Bokeh use the baseline
    // multiplier; Anamorphic Bokeh adds its directional streak separately.
    // Polygonal Bokeh applies its CoC-weighted blade-edge gain, while
    // Physically-based Bokeh applies its radial CoC-edge gain.
    float dofCaStrength = EFX_DOF_OverrideCA
        ? (caStrength * saturate(coc * 2.0) * implCaMult)
        : caStrength;
    // When OverrideCA is off, caGate is zero so the DoF effect does not
    // duplicate the Framework's full-screen Chromatic Aberration.
    // The local fringe is evaluated only when its pre-sampled gate is
    // nonzero. That gate combines CoC, layer coverage, field blur and the
    // resolved depth band; the far-field cutoff then limits it to distant
    // objects without another presence multiplier.

    float caGate = EFX_DOF_OverrideCA ? (fringeGate * saturate(signedCoC * EFX_DOF_CAFarFieldCutoff)) : 0.0;
    float3 fringeDelta = 0.0.xxx;
    // The strength guard is a provably dead-call skip: at dofCaStrength <= 0
    // the shared EFX_CA_Fringe returns exactly 0 (its own strength <= 0
    // early-out) and EFX_DOF_AnamorphicFringe returns exactly 0 (its
    // saturate(strength) <= 0 early-out), so fringeDelta stays 0 whether or
    // not the block runs - skipping it saves the helper-call setup on the
    // CA-Strength-0 configuration without touching any other (dofCaStrength
    // is provably non-negative: the strength slider floors at 0 and every
    // implCaMult factor is non-negative).
    if ((debugMode < 6 || debugMode > 10) && caGate > 0.0 && dofCaStrength > 0.0)
    {
        // The shared dispatcher selects the requested CA model (RGB Shift,
        // Radial Zoom, Spectral Dispersion, Spectral Fringe or Lens Profile).
        // The DoF implementation only modifies the spatial gate and gain.
        fringeDelta = EFX_CA_Fringe(src.rgb, uv, caMode, dofCaStrength,
                                     caSpread) * fringeCompositeScale;
        // Anamorphic Bokeh adds a directional streak on top of the selected
        // CA fringe for Implementation 4 only. The CA Streak Axis controls
        // its horizontal displacement along the aperture's squeeze axis.
        // The default value 2.0 preserves the calibrated streak magnitude;
        // 0.5 halves it and 4.0 doubles it. The streak shares the base
        // fringe's resolved strength, spread and far-field gate.
        if (EFX_DOF_Implementation == 4 && caMode > 0)
        {
            fringeDelta += EFX_DOF_AnamorphicFringe(src.rgb, uv, dofCaStrength,
                                                    caSpread, EFX_DOF_CAStreakAxis) * fringeCompositeScale;
        }
    }
    // The raw layer already contains the CoC/coverage fade. Normal mode
    // therefore needs only the resolved depth region; artistic modes also need
    // an explicit defocus-presence mask so operations such as Add or Difference
    // cannot alter in-focus pixels where rawColor is identical to sourceColor.
    // Apply presence in the region once, keep user opacity unchanged, and let
    // the shared compositor perform the final source/effect blend.
    const float presence = (blendMode == 0) ? 1.0 : dofPresence;
    const float region = EFX_Kernel_DepthGateD(depth, depthState, presence);
    const float effectiveRegion = region;
    const float effectiveOpacity = opacity;
    // Local film grain (Override Film Grain contract): when the override is
    // ON, the shared EFX_Grain_Apply family rides the DoF output scaled by
    // the DoF presence factor, so the grain lands only where the defocus
    // actively contributes; the region gate inside EFX_CompositeMasked
    // restricts it exactly like the CA fringe. When the override is OFF the
    // framework's global full-screen grain pass covers the frame and no local
    // grain applies. Presence-guarded lazy evaluation: at dofPresence <= 0
    // the helper's return is provably exactly 0 (delta * saturate(0), and
    // every grain implementation is finite - the Box-Muller / quasi-HDR
    // helpers floor their denominators), so the synthesis itself is skipped
    // on in-focus pixels instead of running and being multiplied by zero
    // (bit-identical output; the majority of most frames never pays the
    // hash/noise evaluation).
    // Artistic-mode region already carries DoF presence. Normal mode leaves
    // it out of the region because rawColor has its own content fade, so only
    // the Normal-mode grain delta needs explicit presence scaling.
    const float grainPresence = (blendMode != 0) ? 1.0 : dofPresence;
    float3 grainDelta = (EFX_DOF_OverrideGrain && dofPresence > 0.0 && debugMode < 6)
        ? EFX_Kernel_FilmGrainDelta(EFX_DOF_OverrideGrain, grainState, pos.xy, raw.rgb, grainPresence, EFX_DOF_Timer * 0.001, debugMode)
        : 0.0.xxx;
    float4 finalColor = EFX_CompositeMasked(src, raw, blendMode, effectiveOpacity, effectiveRegion, fringeDelta + grainDelta);

    // Shared Debanding & Dithering stage: debanding first, dithering last,
    // applied to the composite output exactly once. The effect-specific
    // diagnostics 7-10 already returned above (right after their
    // dependencies); debug 6 (CoC ramp) still reaches the shared debug
    // compositor and skips the DD stage through the condition below.
    // When OverrideDD is on the DD strength is scoped to the DoF presence
    // so debanding/dithering apply only inside the visible defocus region;
    // when off the composite passes through untouched and inherits the
    // framework's full-screen DebandDither pass (only the shared diagnostic
    // views 11-13 keep their on-demand preview through the else-if below).
    if (debugMode < 6 || debugMode > 10)
    {
        if (EFX_DOF_OverrideDD)
        {
            // Limit local debanding and dithering to the visible defocus
            // region. Diagnostic views remain full-frame previews.
            // Normal output is scoped to both visible defocus and the resolved
            // local/global depth region. The depth sample is already available,
            // so this adds only the shared gate math, not another texture read.
            float ddScope = 1.0;
            if (debugMode < 11 || debugMode > 13)
            {
                ddScope = saturate(dofPresence * depthRegion);
            }
            finalColor = EFX_Kernel_DebandDitherScoped(
                finalColor, uv, pos.xy, ddState, debugMode, 11, ddScope);
        }
        else if (debugMode >= 11 && debugMode <= 13)
        {
            // Override OFF + shared Debanding & Dithering diagnostic view: render
            // the on-demand preview of the resolved (global) systems. The global
            // application itself lives in the framework's full-screen DebandDither
            // pass, which covers the entire frame exactly once before any EchelonFX
            // effect runs - the composite passes through untouched here, so the
            // shared settings are never applied a second time.
            finalColor = EFX_Kernel_DebandDither(finalColor, uv, pos.xy, ddState, debugMode, 11);
        }
        // Override OFF, normal output: inherits the framework's full-screen
        // debanding & dithering application (no per-effect re-application).
    }

    float3 cocDebug = float3(coc, nearW, saturate(abs(signedCoC) * 4.0));
    return EFX_DebugOutputCached(src, raw, finalColor, debugMode, cocDebug, uv, EFX_FWActive,
                                 depthState.layer, depthState.nearBound, depthState.farBound,
                                 depthState.cull, depthState.usable, fw9);
}

technique EchelonFX_DepthOfField <
    enabled = false;
    ui_label = "EchelonFX | Depth of Field";
    ui_tooltip =
        "****************************************************************\n"
        "*                                                              *\n"
        "*                  EchelonFX | Depth of Field                  *\n"
        "*                                                              *\n"
        "****************************************************************\n"
        "\n"
        "Description:\n"
        "Uses scene depth and a focal plane to blur near and far\n"
        "objects while shaping out-of-focus highlights.\n"
        "\n"
        "Implementations:\n"
        "1. Fast Defocus: Uses a compact blur gather for a low-cost\n"
        "   defocus response.\n"
        "\n"
        "2. Foreground/Background Separated: Filters near and far depth\n"
        "   layers independently to reduce cross-layer bleeding.\n"
        "\n"
        "3. Soft Circle of Confusion: Varies blur smoothly with\n"
        "   distance from the focal plane.\n"
        "\n"
        "4. Polygonal Bokeh: Shapes out-of-focus highlights with a\n"
        "   polygonal aperture pattern.\n"
        "\n"
        "5. Anamorphic Bokeh: Stretches the aperture response along an\n"
        "   anamorphic axis.\n"
        "\n"
        "6. Physically-based Bokeh: Uses an aperture-weighted sample\n"
        "   pattern to shape defocused highlights.\n"
        "\n"
        "Usage:\n"
        "Requires usable game depth. Use Autofocus to track a scene\n"
        "point, or disable it and set Focus Distance manually.\n"
        "\n"
        "****************************************************************";
    ui_category_order = "Depth of Field\0Focus System\0Blending\0Film Grain\0Depth Buffer\0Chromatic Aberration\0Debanding & Dithering\0Debug\0";
>
{
    pass FocusSolve { VertexShader = PostProcessVS; PixelShader = EFX_DOF_FocusSolvePS; RenderTarget = EFX_DOF_FocusTex; }
    pass FocusStore { VertexShader = PostProcessVS; PixelShader = EFX_DOF_FocusStorePS; RenderTarget = EFX_DOF_FocusStoreTex; }
    pass CoCTile { VertexShader = PostProcessVS; PixelShader = EFX_DOF_CoCTilePS; RenderTarget = EFX_DOF_CoCTileTex; }
    pass NearLayer { VertexShader = PostProcessVS; PixelShader = EFX_DOF_NearLayerPS; RenderTarget = EFX_DOF_NearLayerTex; }
    pass FarLayer { VertexShader = PostProcessVS; PixelShader = EFX_DOF_FarLayerPS; RenderTarget = EFX_DOF_FarLayerTex; }
    pass Composite { VertexShader = PostProcessVS; PixelShader = EFX_DOF_CompositePS; }
}

