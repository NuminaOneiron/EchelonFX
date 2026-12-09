/*=============================================================================

 _____     _          _             _______  __
| ____|___| |__   ___| | ___  _ __ |  ___\ \/ /
|  _| / __| '_ \ / _ \ |/ _ \| '_ \| |_   \  /
| |__| (__| | | |  __/ | (_) | | | |  _|  /  \
|_____\___|_| |_|\___|_|\___/|_| |_|_|   /_/\_\

This file is open-source and provided to the community "as is" without any express or implied warranties. It may be used and copied freely and without restriction.

===============================================================================

EchelonFX | Depth of Field

Depth of field. Six technically distinct implementations share
one pipeline (focus solve, circle of confusion, near/far
separation and composite): Fast Defocus, Foreground/Background
Separated, Soft Circle of Confusion, Polygonal Bokeh, Anamorphic
Bokeh and Physically-based Bokeh. The Polygonal Bokeh
implementation runs an aperture polygon gather (Hexagon,
Triangle, Square, Pentagon, Heptagon, Octagon and Circle) with
rotation and highlight-aware tap weighting.

=============================================================================*/


#include "../Core/EchelonFX_Kernel.fxh"
#include "../Core/EchelonFX_DepthUsable.fxh"
#include "../Core/EchelonFX_FilmGrain.fxh"
#include "../Core/EchelonFX_ChromaticAberration.fxh"
#include "../Core/EchelonFX_Upsampling.fxh"

#include "../Core/EchelonFX_VolumetricCore.fxh"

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
texture2D EFX_DOF_FocusTex      { Width = 1; Height = 1; Format = RGBA16F; };
texture2D EFX_DOF_FocusStoreTex { Width = 1; Height = 1; Format = RGBA16F; };
sampler2D EFX_DOF_FocusSampler      { Texture = EFX_DOF_FocusTex; };
sampler2D EFX_DOF_FocusStoreSampler { Texture = EFX_DOF_FocusStoreTex; };

// Per-effect runtime source uniforms (the suite-wide frame-sources contract:
// each effect declares its own hidden source uniforms - ReShade merges nothing;
// bufready_depth is silently dropped on ReShade 5.0+, so EFX_DOF_DepthAvailable is
// only the 4.x framework-off fallback - the live depth-presence verdict comes
// from the framework control texture).
uniform float EFX_DOF_Timer < source = "timer"; hidden = true; >;
uniform float EFX_DOF_FrameTime < source = "frametime"; hidden = true; >;
uniform int EFX_DOF_FrameCount < source = "framecount"; hidden = true; >;
uniform bool  EFX_DOF_DepthAvailable < source = "bufready_depth"; hidden = true; >;
// The ReShade runtime publishes the "mousepoint" source in WINDOW PIXEL
// coordinates (the same convention every reference mouse-focus shader
// converts through BUFFER_PIXEL_SIZE / ReShade::PixelSize), not normalized
// UVs. The conversion below is the ONLY consumer; the former direct
// saturate(mousepoint) form read raw pixel values as UVs, which clamped
// almost every cursor position to the bottom-right corner and pinned
// mouse-driven focus there on any resolution above 1x1.
uniform float2 EFX_DOF_MousePoint < source = "mousepoint"; hidden = true; >;

// ---------------------------------------------------------------------------
// "Depth of Field" group - the effect's primary group. Implementation first,
// Quality second (with the trailing Global entry resolving through the shared
// framework quality level), then the unified depth-of-field control contract.
// ---------------------------------------------------------------------------
uniform int EFX_DOF_Implementation < ui_category = "Depth of Field"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "Fast Defocus\0Foreground/Background Separated\0Soft Circle of Confusion\0Polygonal Bokeh\0Anamorphic Bokeh\0Physically-based Bokeh\0"; ui_tooltip = "Active depth-of-field implementation. All six share the unified control contract below, the same near/far layer pipeline and the same focus system; they differ in kernel shape, occlusion handling and cost. Fast Defocus is a depth-ramp defocus without per-tap depth sampling: the least expensive mode (the default). Foreground/Background Separated classifies every sample strictly into the near or far field and composites the near layer over the far layer, which gives the cleanest foreground occlusion. Soft Circle of Confusion is the smooth general-purpose circular defocus. Polygonal Bokeh gathers through the aperture polygon (Bokeh Shape) with highlight-aware weighting. Anamorphic Bokeh stretches the aperture ellipse horizontally. Physically-based Bokeh uses the thin-lens circle-of-confusion formula (Focal Length and F Number below): the near-side CoC is larger than the far-side at the same out-of-focus distance, so the defocus has the near-heavy/far-light character of a real cinema lens; it gathers through the aperture polygon when a non-Circle Bokeh Shape is selected (Circle uses the smooth circular kernel). Each implementation carries a tailored chromatic-aberration response while Override Chromatic Aberration is enabled: Fast Defocus a half-strength fringe, FG/BG Separated the baseline fringe scoped to the far field, Soft Circle of Confusion the baseline fringe, Polygonal Bokeh a 1.2x fringe rising with the defocus (CA Blade Edge Gain), Anamorphic Bokeh the horizontal CA Streak Axis, Physically-based Bokeh the CoC-edge-weighted CA Radial Power.";  ui_category_closed = 1;> = 0;

uniform int EFX_DOF_Quality < ui_category = "Depth of Field"; ui_label = "Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip = "Sampling fidelity of the defocus kernels. Performance samples 5 taps (polygonal aperture: 1 ring), Balanced 9 taps (2 rings), Quality 13 taps (3 rings) and Ultra 21 taps (4 rings, the full kernel). Every tier's outermost ring lands at exactly the Maximum Blur Radius for every kernel - the tiers change only the gather tap density inside the same blur disc (bokeh ring precision, smoothness of the disc gradient), never the disc's extent (the former raw axial/diagonal offsets reached 1.8x at Quality and 3.68x at Ultra; the tier normalization removed that reach difference). Every tier changes both visual fidelity and per-pixel sampling cost; the artistic controls (focus, aperture, field multipliers) are independent of quality. Global follows the shared quality level of the 'EchelonFX | Framework' effect."; > = 1;

uniform float EFX_DOF_Strength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth of Field"; ui_label = "Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Master mix between the game image and the defocused result. 0 bypasses the whole effect: no layer sampling, no focus fetch, no fringe, and the frame is returned untouched in every blend mode. 1 applies the full circle-of-confusion contribution. Scales the finished defocus layer before blending and chromatic aberration, so it never alters the focus or kernel mathematics."; > = 1.0;

uniform float EFX_DOF_Intensity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth of Field"; ui_label = "Intensity"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip = "Slope of the circle-of-confusion ramp: how quickly blur grows as depth leaves the focal range. Values above 1 reach the maximum radius before the full focal range is exhausted; values below 1 stretch the ramp. Differs from Focal Range (the ramp width) and Aperture (the radius scale)."; > = 1.0;

uniform float EFX_DOF_Aperture < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth of Field"; ui_label = "Aperture"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.05; ui_tooltip = "Lens-aperture-style scale on the circle of confusion. 1.0 is neutral, 0 closes the aperture entirely (no defocus anywhere; both layer gathers skip their work), higher values simulate wider apertures with larger blur discs at the same focal range. Scales the blur radius, not the focal range."; > = 1.0;

uniform float EFX_DOF_MaxRadius < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth of Field"; ui_label = "Maximum Blur Radius (Pixels)"; ui_min = 0.0; ui_max = 16.0; ui_step = 0.5; ui_tooltip = "Largest blur radius in pixels, reached at full circle of confusion. With the Polygonal Bokeh aperture kernel the radius is identical at every quality tier (the tiers change the gather tap density inside this disc). Large radii expose the screen-space nature of the gather (halos at high-contrast silhouettes); reduce Aperture if they appear."; > = 5.0;

uniform float EFX_DOF_NearBlur < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth of Field"; ui_label = "Near-Field Blur"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Multiplier on the blur radius inside the near field (closer than the focus plane). 0 keeps the foreground sharp and blurs only the background (the default); 1 applies the full radius."; > = 0.0;

uniform float EFX_DOF_FarBlur < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth of Field"; ui_label = "Far-Field Blur"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Multiplier on the blur radius inside the far field (beyond the focus plane). 0 keeps the background sharp and blurs only the foreground; 1 applies the full radius (the default)."; > = 1.0;

uniform int EFX_DOF_PhysicalBokehHeader < ui_type = "radio"; ui_category = "Depth of Field"; ui_label = " "; ui_text = "\nDepth of Field : Lens Geometry"; ui_tooltip = "Section label, not a functional control. The settings below configure lens geometry."; > = 0;

uniform float EFX_DOF_FocalLength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth of Field"; ui_label = "Focal Length (100mm units)"; ui_min = 0.1; ui_max = 3.0; ui_step = 0.05; ui_tooltip = "Physically-based Bokeh only: lens focal length in hundreds of millimeters (1.0 = 100mm, the default; 0.5 = 50mm, a wider lens with a smaller circle of confusion; 2.0 = 200mm, a telephoto with a larger one). Focal Length squared divided by F Number scales the lens-derived blur. Neutral for the other implementations."; > = 1.0;

uniform float EFX_DOF_FNumber < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth of Field"; ui_label = "F Number (f-stops)"; ui_min = 1.0; ui_max = 22.0; ui_step = 0.1; ui_tooltip = "Physically-based Bokeh only: lens f-number (aperture ratio). Lower values (wider aperture, e.g. 1.4) give a larger circle of confusion (more blur); higher values (stopped down, e.g. 8.0) a smaller one. Focal Length squared divided by F Number scales the lens-derived blur. Neutral for the other implementations."; > = 2.8;

uniform int EFX_DOF_BokehHighlightsHeader < ui_type = "radio"; ui_category = "Depth of Field"; ui_label = " "; ui_text = "\nDepth of Field : Bokeh Response"; ui_tooltip = "Section label, not a functional control. The settings below configure bokeh response."; > = 0;

uniform float EFX_DOF_BokehThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth of Field"; ui_label = "Bokeh Threshold"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Luminance above which highlight-aware bokeh weighting begins, in scene-referred units (every tap at or above 1.0 counts as a full highlight, so HDR highlights saturate the gate): taps brighter than this contribute proportionally more energy, the classic photographic bokeh behavior. Used by Polygonal, Anamorphic and Physically-based Bokeh; the smooth kernels stay luminance-neutral."; > = 0.7;

uniform float EFX_DOF_BokehIntensity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth of Field"; ui_label = "Bokeh Intensity"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.05; ui_tooltip = "Gain of the highlight-aware bokeh weighting above the Bokeh Threshold. 0 gives every tap equal weight (no bokeh pop); higher values make bright lights dominate inside the blur discs (up to 4.0). The gather stays energy-normalized through the weight sum, so a disc never exceeds its brightest tap. Used by Polygonal, Anamorphic and Physically-based Bokeh."; > = 0.4;

uniform float EFX_DOF_BokehScale < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth of Field"; ui_label = "Bokeh Scale"; ui_min = 0.5; ui_max = 3.0; ui_step = 0.05; ui_tooltip = "Uniform scale on the gather radius of the shaped-aperture bokeh implementations: multiplies the circle-of-confusion radius so every bokeh shape grows (or shrinks below 1.0) in both axes without changing the focus solve or the field classification. 1.0 = the neutral radius. Applies to Polygonal, Anamorphic and Physically-based Bokeh only; no effect on Fast Defocus, FG/BG Separated or Soft Circle of Confusion."; > = 1.0;

uniform int EFX_DOF_BokehTintMode < ui_category = "Depth of Field"; ui_label = "Bokeh Tint Mode"; ui_type = "combo"; ui_items = "Natural\0Chroma\0Source\0Warm\0Cold\0Custom\0Chromaticity Luma\0Luminance Hue"; ui_tooltip = "Natural, Chroma, Source, Warm, Cold, Custom, Chromaticity Luma, Luminance Hue. Original preset IDs 0-5 are unchanged. Hybrid modes use Bokeh Tint as the palette anchor and affect only shaped highlight discs."; > = 2;

uniform float3 EFX_DOF_BokehTint < ui_category = "Depth of Field"; ui_label = "Bokeh Tint"; ui_type = "color"; ui_tooltip = "Tint applied to the shaped highlight bokeh discs while Bokeh Tint Mode is Custom; the general defocus blur keeps the source color. The default matches the Natural preset's warm-neutral cast, so Custom starts exactly where Natural is."; > = float3(1.0, 0.96, 0.90);

uniform int EFX_DOF_PolygonalBokehHeader < ui_type = "radio"; ui_category = "Depth of Field"; ui_label = " "; ui_text = "\nDepth of Field : Polygonal Bokeh"; ui_tooltip = "Section label, not a functional control. The settings below configure polygonal bokeh."; > = 0;

uniform int EFX_DOF_BokehShape < ui_category = "Depth of Field"; ui_label = "Bokeh Shape"; ui_type = "combo"; ui_items = "Hexagon\0Triangle\0Square\0Pentagon\0Heptagon\0Octagon\0Circle\0"; ui_tooltip = "Aperture polygon of the Polygonal Bokeh implementation, and of Physically-based Bokeh whenever a non-Circle shape is selected: each gather ring visits the chosen polygon's vertices at the ring's radius fraction, so the highlight bokeh takes the aperture's N-fold geometry. Hexagon (6 vertices, the default), Triangle (3), Square (4), Pentagon (5), Heptagon (7), Octagon (8); Circle places 8 taps at the half-sector offsets (a round ring) and routes Physically-based Bokeh through the circular kernel. Ignored by the other implementations."; > = 0;

uniform float EFX_DOF_BokehRotation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth of Field"; ui_label = "Bokeh Rotation (Degrees)"; ui_min = -180.0; ui_max = 180.0; ui_step = 1.0; ui_tooltip = "Rotation of the aperture polygon in degrees for Polygonal Bokeh (and Physically-based Bokeh with a non-Circle shape): rotates the bokeh shape and its highlight clusters. The gather cost is unchanged. Ignored by the other implementations."; > = 0.0;

uniform float EFX_DOF_OpticalVignette < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth of Field"; ui_label = "Optical Vignette"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip = "Polygonal Bokeh (and Physically-based Bokeh with a non-Circle shape): edge darkening of the bokeh, the cat's-eye effect of a real lens whose barrel partially occludes the aperture off-axis. 0 = no darkening (the default). Values blend continuously from the undarkened ring toward the full cat's-eye model at 2.0: the cosine-fourth darkening scaled by the pixel's field angle and the ring radius (the screen corners darken most, floored at 25% brightness of the rim) plus the outer rings' occlusion-driven core shrink. No effect on the other implementations."; > = 0.0;

uniform float EFX_DOF_SphericalAberration < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth of Field"; ui_label = "Spherical Aberration"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Polygonal Bokeh and Physically-based Bokeh (polygon shapes): spherical aberration of the aperture. Positive values (undercorrected) brighten the aperture rim, giving the soft glowing bokeh of an undercorrected lens; negative values (overcorrected) brighten the core for the harsher look of an overcorrected lens. 0 = none (the default). Neutral for the other implementations."; > = 0.0;

uniform int EFX_DOF_AnamorphicBokehHeader < ui_type = "radio"; ui_category = "Depth of Field"; ui_label = " "; ui_text = "\nDepth of Field : Anamorphic Bokeh"; ui_tooltip = "Section label, not a functional control. The settings below configure anamorphic bokeh."; > = 0;

uniform float EFX_DOF_Anamorphic < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth of Field"; ui_label = "Anamorphic Stretch"; ui_min = 1.0; ui_max = 8.0; ui_step = 0.1; ui_tooltip = "Horizontal elongation of the Anamorphic Bokeh aperture ellipse (1.0 = round). The vertical reach shrinks to 1/sqrt of the stretch, so the effective squeeze ratio is stretch^1.5 (about 2.4:1 at the default 1.8, 8:1 at 4.0, 22.6:1 at 8.0); for a 2x cinema squeeze set about 1.6. Bright highlights smear horizontally. Ignored by the other implementations."; > = 1.8;

uniform float EFX_DOF_AnamorphicSpread < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth of Field"; ui_label = "Anamorphic Spread"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip = "Anamorphic Bokeh only: how much the stretch grows with distance from the screen center. 0 (the default) = uniform stretch everywhere; higher values make the bokeh rounder at the screen center and more elongated toward the edges, like a real anamorphic lens. Values above 1.0 push the radial blend toward the fully stretched edge profile sooner (clamped to the Stretch value). Neutral for the other implementations."; > = 0.0;

uniform float EFX_DOF_AnamorphicAlignment < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth of Field"; ui_label = "Anamorphic Alignment"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Anamorphic Bokeh only: how much the ellipse axis rotates toward the screen-center radial direction. 0 (the default) = horizontal stretch; higher values make the ellipse follow the radial direction so off-axis highlights bend around the screen center, like a real anamorphic lens. Neutral for the other implementations."; > = 0.0;

uniform int EFX_DOF_LayerReconstructionHeader < ui_type = "radio"; ui_category = "Depth of Field"; ui_label = " "; ui_text = "\nDepth of Field : Layer Reconstruction"; ui_tooltip = "Section label, not a functional control. The settings below configure layer reconstruction."; > = 0;

uniform bool EFX_DOF_EdgeAwareLift < ui_category = "Depth of Field"; ui_label = "Edge-Aware Layer Lift"; ui_tooltip = "Opt-in composite lift: the half-resolution near/far layers are upsampled with a depth-agreement-weighted joint-bilateral filter instead of plain bilinear. The four surrounding layer texels are weighted by their depth agreement with the pixel's full-resolution depth, so a silhouette edge inherits the defocus of the correct side instead of a blurred average (cleaner edges around in-focus subjects; a resolution-level disocclusion falls back to the strongest texel). Only the layer color lifts edge-aware; coverage stays bilinear. Off (the default) = bilinear lift. Costs 16 extra texture fetches per defocused pixel."; > = false;

uniform float EFX_DOF_LiftDepthThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth of Field"; ui_label = "Lift Depth Threshold"; ui_min = 0.005; ui_max = 0.1; ui_step = 0.005; ui_tooltip = "Depth-agreement threshold of the Edge-Aware Layer Lift as a fraction of the pixel's depth: a layer texel's weight falls to half when its depth differs from the pixel's by this fraction. Smaller values track silhouettes harder (sharper edges, more disocclusion fallbacks); larger values tolerate depth variation (softer edges). Active only while Edge-Aware Layer Lift is enabled."; > = 0.02;























uniform bool EFX_DOF_OverrideCA < ui_category = "Chromatic Aberration"; ui_category_toggle = 1; ui_label = "Override Chromatic Aberration"; ui_tooltip = "When enabled, uses its own Chromatic Aberration settings, restricted to the areas or regions where the depth of field is active (the fringe is scoped by the defocus presence and is exclusive to far-field objects). CA is implicitly active for this effect (the local CA mode applies even if the framework's CA is None). When disabled, no local fringe applies here and the framework's global full-screen Chromatic Aberration settings apply.";  ui_category_closed = 1;> = false;

uniform int EFX_DOF_CA < ui_category = "Chromatic Aberration"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "None\0RGB Shift\0Radial Zoom\0Spectral Dispersion\0Spectral Fringe\0Lens Profile\0"; ui_tooltip = "Lens-fringe style applied to the composited result, active only inside the blurred region of the depth of field. None costs nothing: the fringe signal short-circuits to exactly zero before any chromatic-aberration sampling happens. RGB Shift translates the red/blue channels radially, Radial Zoom scales them about the screen center, Spectral Fringe sweeps an 8-tap energy-normalized wavelength spread along the radial direction, Lens Profile applies the physical radial model (aspect-corrected, radius^power falloff, red/blue amplitudes 1.0), and Spectral Dispersion sweeps a 7-wavelength prism-style dispersion (Cauchy-equation wavelength-dependent offset, shorter wavelengths bend more; CIE-palette RGB weighting, DC-normalized so flat fields reproduce exactly). The fringe is a compositing-stage signal and never touches the circle-of-confusion generation, the focus system or the near/far classification."; > = 0;

uniform float EFX_DOF_CAStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Chromatic Aberration"; ui_label = "CA Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Displacement magnitude of the selected chromatic-aberration style, additionally scaled by the circle of confusion (zero in focus, full strength at half the maximum CoC). 0 disables the fringing entirely."; > = 0.1;

uniform float EFX_DOF_CASpread < __UNIFORM_SLIDER_FLOAT1 ui_category = "Chromatic Aberration"; ui_label = "CA Spread"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip = "Scales the spatial spread of the chromatic-aberration fringe: 1.0 (the default) keeps each style's calibrated displacement, higher values widen the fringe, lower values tighten it (0 collapses the channels into one achromatic sample). Applies only while 'Override Chromatic Aberration' is enabled; otherwise the framework's global spread is inherited."; > = 1.0;

uniform float EFX_DOF_CAFarFieldCutoff < __UNIFORM_SLIDER_FLOAT1 ui_category = "Chromatic Aberration"; ui_label = "CA Far-Field Cutoff"; ui_min = 1.0; ui_max = 32.0; ui_step = 0.5; ui_tooltip = "How far beyond the focus plane the local chromatic aberration reaches full strength: the fringe is deliberately exclusive to distant (far-field) objects - zero at and in front of the focus plane (where the subject sits in third-person view), ramping up with the signed circle of confusion. The default 8 reaches full strength at 1/8 (0.125) of the maximum circle-of-confusion range beyond the focus depth; higher values confine the fringe to deeper background (a tighter, more distant-only halo); lower values bring it closer to the focus plane. Only active while Override Chromatic Aberration is enabled with a CA Strength above 0."; > = 8.0;

uniform float EFX_DOF_CARadialPower < __UNIFORM_SLIDER_FLOAT1 ui_category = "Chromatic Aberration"; ui_label = "CA Radial Power"; ui_min = 0.5; ui_max = 4.0; ui_step = 0.1; ui_tooltip = "Physically-based Bokeh only, while Override Chromatic Aberration is enabled: additive CA boost concentrated at the circle-of-confusion edge, where chromatic separation is most visible. 1.0 (the default) = no change; higher values raise the fringe smoothly from the CoC center up to (value x CA) at full defocus. No effect on the other implementations."; > = 1.0;

uniform float EFX_DOF_CAStreakAxis < __UNIFORM_SLIDER_FLOAT1 ui_category = "Chromatic Aberration"; ui_label = "CA Streak Axis"; ui_min = 0.5; ui_max = 4.0; ui_step = 0.1; ui_tooltip = "Anamorphic Bokeh only, while Override Chromatic Aberration is enabled and the CA Implementation is not None: adds a horizontal streak component on top of the selected CA fringe, along the anamorphic squeeze axis. The component scales the RGB Shift per-axis displacement (strength x 0.05 x spread) by this value: 2.0 (the default) is the standard squeeze strength, 0.5 halves it, 4.0 doubles it. It shares the CA Strength / CA Spread and the far-field gate of the base fringe."; > = 2.0;

uniform float EFX_DOF_CABladeEdgeGain < __UNIFORM_SLIDER_FLOAT1 ui_category = "Chromatic Aberration"; ui_label = "CA Blade Edge Gain"; ui_min = 0.0; ui_max = 3.0; ui_step = 0.05; ui_tooltip = "Polygonal Bokeh only, while Override Chromatic Aberration is enabled: scales the local CA gain with the circle of confusion. 0 gives the uniform 1.2x fringe at every defocus; higher values raise the gain linearly with the CoC toward 1.2 x (1 + value) at full defocus (the 1.0 default = 2.4x, 3.0 = 4.8x), concentrating the fringe where the polygon vertices form. No effect on the other implementations."; > = 1.0;












// Tier 2 opt-in composite lift (the shared EchelonFX_Common.fxh bilateral
// upsample core): the half-resolution near/far layers lift edge-aware
// against the receiver's full-resolution depth instead of plain bilinear.



// ---------------------------------------------------------------------------
// "Focus System" group - all focus-related parameters consolidated in one
// place (the autofocus system, target selection, temporal focus behavior and
// the manual focus plane with its sharp span). No framework counterpart.
// ---------------------------------------------------------------------------
uniform bool EFX_DOF_SkyEnable < ui_category = "Sky Atmosphere"; ui_category_toggle = 1; ui_label = "Enable Sky Atmosphere"; ui_tooltip = "Enables the analytic sky gradient, sun disk and depth-dependent aerial haze. Atmosphere is generated before the near/far gathers, so Depth of Field focus, aperture and blur also affect the sky and horizon."; ui_category_closed = 1; > = false;

uniform int EFX_DOF_SkyImplementation < ui_category = "Sky Atmosphere"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "Analytic Sky\0Aerial Perspective"; ui_tooltip = "Analytic Sky generates a horizon gradient and sun disk. Aerial Perspective adds depth-dependent haze and desaturation to distant scene pixels."; > = 0;

uniform float EFX_DOF_SkyStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Sky Atmosphere"; ui_label = "Strength"; ui_min = 0; ui_max = 1; ui_step = 0.05; ui_tooltip = "Scales the generated sky or aerial haze before it enters the Depth of Field source gathers. 0 leaves the scene source unchanged."; > = 1;

uniform int EFX_DOF_SkyHorizonHeader < ui_type = "radio"; ui_category = "Sky Atmosphere"; ui_label = " "; ui_text = "\nSky Atmosphere : Horizon & Atmospheric Body"; ui_tooltip = "Section label, not a functional control. The settings below shape the horizon gradient and atmospheric haze."; > = 0;

uniform float EFX_DOF_SkyHorizonHeight < __UNIFORM_SLIDER_FLOAT1 ui_category = "Sky Atmosphere"; ui_label = "Horizon Height"; ui_min = 0.2; ui_max = 0.8; ui_step = 0.005; ui_tooltip = "Vertical position of the horizon transition in normalized screen coordinates."; > = 0.52;

uniform float EFX_DOF_SkyHorizonSoftness < __UNIFORM_SLIDER_FLOAT1 ui_category = "Sky Atmosphere"; ui_label = "Horizon Softness"; ui_min = 0.01; ui_max = 0.25; ui_step = 0.005; ui_tooltip = "Width of the transition between horizon and zenith colors. Larger values soften the boundary."; > = 0.1;

uniform float EFX_DOF_SkyTurbidity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Sky Atmosphere"; ui_label = "Turbidity"; ui_min = 1; ui_max = 10; ui_step = 0.25; ui_tooltip = "Atmospheric haze density in the analytic sky. Higher values broaden and soften the horizon haze."; > = 3;

uniform int EFX_DOF_SkySunHeader < ui_type = "radio"; ui_category = "Sky Atmosphere"; ui_label = " "; ui_text = "\nSky Atmosphere : Sun & Illumination"; ui_tooltip = "Section label, not a functional control. The settings below position and shape the analytic sun disk."; > = 0;

uniform float EFX_DOF_SkySunAzimuth < __UNIFORM_SLIDER_FLOAT1 ui_category = "Sky Atmosphere"; ui_label = "Sun Azimuth"; ui_min = 0; ui_max = 360; ui_step = 1; ui_tooltip = "Horizontal sun direction in degrees around the sky."; > = 45;

uniform float EFX_DOF_SkySunElevation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Sky Atmosphere"; ui_label = "Sun Elevation"; ui_min = -30; ui_max = 90; ui_step = 1; ui_tooltip = "Vertical sun angle in degrees. At or below the horizon, the sun disk is hidden while horizon glow remains."; > = 35;

uniform float EFX_DOF_SkySunSize < __UNIFORM_SLIDER_FLOAT1 ui_category = "Sky Atmosphere"; ui_label = "Sun Disk Size"; ui_min = 0.001; ui_max = 0.08; ui_step = 0.001; ui_tooltip = "Angular-size approximation of the sun disk in normalized screen coordinates."; > = 0.012;

uniform float EFX_DOF_SkySunIntensity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Sky Atmosphere"; ui_label = "Sun Intensity"; ui_min = 0; ui_max = 8; ui_step = 0.05; ui_tooltip = "Brightness of the sun disk and its forward-scattered glow."; > = 2;

uniform int EFX_DOF_SkyAerialHeader < ui_type = "radio"; ui_category = "Sky Atmosphere"; ui_label = " "; ui_text = "\nSky Atmosphere : Aerial Perspective"; ui_tooltip = "Section label, not a functional control. The settings below shape depth-dependent haze on distant scene pixels."; > = 0;

uniform float EFX_DOF_SkyAerialStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Sky Atmosphere"; ui_label = "Aerial Perspective Strength"; ui_min = 0; ui_max = 1; ui_step = 0.01; ui_tooltip = "Amount of depth-dependent aerial haze in Aerial Perspective mode. Requires usable depth."; > = 0.65;

uniform float EFX_DOF_SkyAerialStart < __UNIFORM_SLIDER_FLOAT1 ui_category = "Sky Atmosphere"; ui_label = "Aerial Perspective Start"; ui_min = 0; ui_max = 0.95; ui_step = 0.005; ui_tooltip = "Normalized depth where aerial haze begins to appear."; > = 0.25;

uniform float EFX_DOF_SkyAerialEnd < __UNIFORM_SLIDER_FLOAT1 ui_category = "Sky Atmosphere"; ui_label = "Aerial Perspective End"; ui_min = 0.05; ui_max = 1; ui_step = 0.005; ui_tooltip = "Normalized depth where aerial haze reaches full strength."; > = 0.95;

uniform float EFX_DOF_SkyAerialDesaturation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Sky Atmosphere"; ui_label = "Aerial Desaturation"; ui_min = 0; ui_max = 1; ui_step = 0.05; ui_tooltip = "How strongly distant scene colors move toward neutral as aerial haze increases."; > = 0.35;

uniform int EFX_DOF_SkyPaletteHeader < ui_type = "radio"; ui_category = "Sky Atmosphere"; ui_label = " "; ui_text = "\nSky Atmosphere : Sky Palette"; ui_tooltip = "Section label, not a functional control. The settings below define the zenith and horizon colors."; > = 0;

uniform float3 EFX_DOF_SkyZenithColor < ui_category = "Sky Atmosphere"; ui_label = "Zenith Color"; ui_type = "color"; ui_tooltip = "Color at the zenith, the upper part of the analytic sky."; > = float3(0.25, 0.50, 0.85);

uniform float3 EFX_DOF_SkyHorizonColor < ui_category = "Sky Atmosphere"; ui_label = "Horizon Color"; ui_type = "color"; ui_tooltip = "Color at the horizon and the base tint of aerial haze."; > = float3(0.72, 0.78, 0.82);

uniform bool EFX_DOF_Autofocus < ui_category = "Focus System"; ui_label = "Enable Autofocus"; ui_tooltip = "Resolve the focus plane from the scene depth each frame instead of the Focus Distance slider: a 9-point ring around the Autofocus Target (or the mouse position while Mouse-Driven Focus is on) is averaged with nearer samples weighted more, so the focus locks onto the closest subject under the target like a viewfinder. While no usable depth exists the previous focus is held (no snap in menus or cinematics). Off: Focus Distance rules directly.";  ui_category_closed = 1;> = false;
uniform float2 EFX_DOF_AutofocusTarget < __UNIFORM_SLIDER_FLOAT2 ui_category = "Focus System"; ui_label = "Autofocus Target"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip = "Screen point (normalized coordinates) the autofocus ring samples around. Place it over the subject that should stay in focus. Used only while Autofocus is enabled and Mouse-Driven Focus is off."; > = float2(0.5, 0.5);
uniform float EFX_DOF_AutofocusSpread < __UNIFORM_SLIDER_FLOAT1 ui_category = "Focus System"; ui_label = "Autofocus Spread"; ui_min = 0.0; ui_max = 0.2; ui_step = 0.005; ui_tooltip = "Radius of the autofocus depth ring in normalized screen units. Larger spreads average a wider scene area (more stable, less precise); 0 samples exactly the target point."; > = 0.05;
uniform bool EFX_DOF_MouseFocus < ui_category = "Focus System"; ui_label = "Enable Mouse-Driven Focus"; ui_tooltip = "Moves the autofocus target to the current mouse position each frame (requires Autofocus). The Focus Target & Depth debug view marks the active target."; > = false;
uniform float EFX_DOF_FocusSmoothing < __UNIFORM_SLIDER_FLOAT1 ui_category = "Focus System"; ui_label = "Focus Smoothing"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Temporal glide of the focus plane, frame-rate independent. 0 snaps to the new focus instantly; higher values glide proportionally slower, like a rack focus. The glide runs in reciprocal-depth (diopter) space, the response of a real focus ring. Applies to autofocus changes and Focus Distance changes alike."; > = 0.5;
uniform float EFX_DOF_FocusDepth < __UNIFORM_SLIDER_FLOAT1 ui_category = "Focus System"; ui_label = "Focus Distance"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip = "Manual focus plane in normalized linearized depth (0 = near plane, 1 = far plane). Used directly while Autofocus is off, and as the fallback while no usable depth and no focus history exist (with history the previous focus is held instead). Check the Depth Buffer debug view before tuning."; > = 0.35;
uniform float EFX_DOF_FocusRange < __UNIFORM_SLIDER_FLOAT1 ui_category = "Focus System"; ui_label = "Focal Range"; ui_min = 0.005; ui_max = 0.5; ui_step = 0.005; ui_tooltip = "Depth span around the focus plane that stays sharp; beyond it the circle of confusion ramps toward the maximum radius. Halving the value doubles the defocus slope. Near Focal Range and Far Focal Range below override each side when they are above 0."; > = 0.12;
uniform float EFX_DOF_NearRange < __UNIFORM_SLIDER_FLOAT1 ui_category = "Focus System"; ui_label = "Near Focal Range"; ui_min = 0.0; ui_max = 0.5; ui_step = 0.005; ui_tooltip = "Depth span on the camera side of the focus plane that stays sharp (real lenses defocus asymmetrically: the near field usually falls off faster than the far field). 0 (the default) follows the shared Focal Range; a positive value overrides the near side only."; > = 0.0;
uniform float EFX_DOF_FarRange < __UNIFORM_SLIDER_FLOAT1 ui_category = "Focus System"; ui_label = "Far Focal Range"; ui_min = 0.0; ui_max = 0.5; ui_step = 0.005; ui_tooltip = "Depth span on the far side of the focus plane that stays sharp. 0 (the default) follows the shared Focal Range; a positive value overrides the far side only."; > = 0.0;

// ---------------------------------------------------------------------------
// Shared framework systems. Order: Blending -> Film Grain -> Depth Buffer ->
// Chromatic Aberration -> Debanding & Dithering -> Debug. Each group resolves
// through the centralized EchelonFX kernel contract with its own Override
// toggle first; disabling an override inherits the framework globals,
// enabling it uses the local values (stored local values are never destroyed
// by switching).
// ---------------------------------------------------------------------------
uniform bool EFX_DOF_OverrideBlend < ui_category = "Blending"; ui_category_toggle = 1; ui_label = "Override Blending Mode"; ui_tooltip = "When enabled, uses its own Blend Mode and Opacity, restricted to the areas or regions where the depth of field is active (the defocus presence gates the blend exactly like the effect itself). When disabled, the framework's global full-screen Blending settings apply.";  ui_category_closed = 1;> = false;
uniform int EFX_DOF_Blend < ui_category = "Blending"; ui_label = "Blend Mode"; ui_type = "combo"; ui_items = "Normal\0Add\0Screen\0Multiply\0Overlay\0Soft Light\0Hard Light\0Difference\0Lighten\0Darken\0Color Dodge\0Color Burn\0Exclusion\0Hue\0Saturation\0Color\0Luminosity\0Linear Burn\0Linear Dodge\0Vivid Light\0Linear Light\0Pin Light\0Hard Mix\0"; ui_tooltip = "Composite method for the depth-of-field layer. Normal composites the layer through the effect's own regional composition (the circle-of-confusion gate times the layer coverage, applied once); Add through Darken are the classic per-channel blends; Color Dodge through Hard Mix extend the set with the Photoshop-style separable equations and the W3C non-separable Hue/Saturation/Color/Luminosity modes. The artistic modes activate only where the circle of confusion actually blurs the image."; > = 0;
uniform float EFX_DOF_Opacity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Blending"; ui_label = "Opacity"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Final mix between the game image and the composited depth of field. While Override Blending Mode is on it is scaled by the defocus presence, so it never leaks into sharp pixels."; > = 1.0;


// Film Grain group (Override toggle first; the local grain rides this effect's
// own output inside its region while ON - the framework's global full-screen
// grain pass covers the frame while OFF).
uniform bool EFX_DOF_OverrideGrain < ui_category = "Film Grain"; ui_category_toggle = 1; ui_label = "Override Film Grain"; ui_tooltip = "When enabled, this effect applies its own film grain (the settings below) restricted to the areas or regions where the depth of field is active, layered on top of the framework's global full-screen grain pass. When disabled, no local grain is applied here and the frame inherits the framework's global Film Grain settings.";  ui_category_closed = 1;> = false;
uniform int EFX_DOF_Grain < ui_category = "Film Grain"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "None\0Emulsion\0Digital Sensor\0Energy Conservative\0Rotated Perlin\0Gaussian Multiplicative\0Density Perlin\0Quantized Halide\0Simplex Gradient\0Correlated Grain\0"; ui_tooltip = "LOCAL grain synthesis method, active only when Override Film Grain is enabled: Emulsion (value-noise cells), Digital Sensor (gaussians), Energy Conservative (white noise), Rotated Perlin fields, Gaussian Multiplicative gain, Density Perlin, Quantized Halide, Simplex Gradient. The same generators the framework's Film Grain Implementation routes to."; > = 0;
uniform float EFX_DOF_GrainAmount < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Amount"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Film Grain Amount - only active when Override Film Grain is enabled. Strength of the grain (0 bypasses before any noise evaluation)."; > = 0.0;
uniform float EFX_DOF_GrainSize < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Size"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip = "LOCAL override of the framework's Film Grain Size - only active when Override Film Grain is enabled. Grain cell size in pixels."; > = 1.0;
uniform float EFX_DOF_GrainAnchor < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Anchor"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Grain Anchor - only active when Override Film Grain is enabled. The luminance the grain response is centered on."; > = 0.18;
uniform float EFX_DOF_GrainShadowReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Shadow Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Grain Shadow Reach - only active when Override Film Grain is enabled. How far below the anchor the grain response fades out."; > = 0.18;
uniform float EFX_DOF_GrainHighlightReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Highlight Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Grain Highlight Reach - only active when Override Film Grain is enabled. How far above the anchor the grain response fades out."; > = 0.5;
uniform float EFX_DOF_GrainDecorrelation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Color Decorrelation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "LOCAL override of the framework's Grain Color Decorrelation - only active when Override Film Grain is enabled. Mix between monochrome grain and independent per-channel dye-layer grain."; > = 0.0;
uniform bool EFX_DOF_OverrideDepth < ui_category = "Depth Buffer"; ui_category_toggle = 1; ui_label = "Override Depth Buffer"; ui_tooltip = "When enabled, uses its own Depth Buffer settings, with the depth-gated region scoped to the areas or regions where the depth of field is active (the gate output is multiplied by the defocus presence). Depth is implicitly active for this effect regardless of the framework's Depth Detection toggle. When disabled, the framework's global full-screen Depth Buffer settings apply.";  ui_category_closed = 1;> = false;
uniform int EFX_DOF_DepthLayer < ui_category = "Depth Buffer"; ui_label = "Depth Range"; ui_type = "combo"; ui_items = "Full Screen\0Foreground\0Midground\0Background\0Midground + Background\0Custom Range\0"; ui_tooltip = "Limits where the effect renders, in ReShade normalized linearized depth. Full Screen lets the circle of confusion drive the region at zero extra cost - the defocus kernels still consume depth everywhere, because focus, circle of confusion and near/far separation fundamentally require it. Foreground, Midground and Background gate the final contribution to one depth third of the scene; Custom Range uses the two sliders below. The near and far layers are the culling points; Culling softness widens them into a smooth transition."; > = 0;
uniform float EFX_DOF_DepthNear < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Near Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip = "Near culling point for the Custom Range preset, in normalized linearized depth (0 = near plane). Ignored by the other presets."; > = 0.0;
uniform float EFX_DOF_DepthFar < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Far Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip = "Far culling point for the Custom Range preset, in normalized linearized depth (1 = far plane / sky). Ignored by the other presets."; > = 1.0;
uniform float EFX_DOF_DepthCull < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Culling Softness"; ui_min = 0.0; ui_max = 0.25; ui_step = 0.005; ui_tooltip = "Width of the smooth transition at both culling points. 0 produces a hard step; larger values feather the near/far boundaries so the gate never shows as a visible edge."; > = 0.02;








// ---------------------------------------------------------------------------
// Debanding & Dithering group - the per-effect counterpart of the
// framework globals, applied to this effect's composite output through the
// shared kernel stage (Override toggle first; inherits the framework globals
// while OFF; stored values survive switching in either direction).
// ---------------------------------------------------------------------------
uniform bool EFX_DOF_OverrideDD < ui_category = "Debanding & Dithering"; ui_category_toggle = 1; ui_label = "Override Debanding & Dithering"; ui_tooltip = "When enabled, uses its own Debanding & Dithering settings, restricted to the areas or regions where the depth of field is active (outside the visible defocus region the stage passes the composite through untouched). DD is implicitly active for this effect (the local modes apply even if the framework's modes are Off). When disabled, the framework's global full-screen settings apply.";  ui_category_closed = 1;> = false;
uniform int EFX_DOF_DebandMode < ui_category = "Debanding & Dithering"; ui_label = "Debanding System"; ui_type = "combo"; ui_items = "Off\0Standard\0Advanced\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Debanding system' selector, applied to this effect's composite output only while 'Override Debanding & Dithering' is enabled. Off costs nothing; Standard runs one neighborhood pass at the resolved sampling quality; Advanced runs two passes, the second at a doubled radius, for wider banding steps. The acceptance threshold is bit-depth aware, edges and detail above the threshold are preserved, and the stage is skipped entirely while both systems are Off."; > = 0;
uniform float EFX_DOF_DebandStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Debanding Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Per-effect counterpart of the framework's 'Debanding strength' slider: how far threshold-accepted neighborhood evidence may pull this effect's output toward the local average. Applies only while 'Override Debanding & Dithering' is enabled."; > = 0.75;
uniform float EFX_DOF_DebandThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Banding Detection Threshold"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.05; ui_tooltip = "Per-effect counterpart of the framework's 'Banding detection threshold' slider, in LSB units of the resolved output bit depth: samples within this distance count as banding evidence, anything beyond is preserved as detail. Applies only while 'Override Debanding & Dithering' is enabled."; > = 1.0;
uniform int EFX_DOF_DebandSampling < ui_category = "Debanding & Dithering"; ui_label = "Sampling Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Sampling quality' selector: Performance and Balanced sample 4 taps in one iteration, Quality and Ultra run two iterations (8 taps) with Ultra fading acceptance smoothly. Global follows the shared quality level of the 'EchelonFX | Framework' effect. Applies only while 'Override Debanding & Dithering' is enabled."; > = 4;
uniform int EFX_DOF_DitherMode < ui_category = "Debanding & Dithering"; ui_label = "Dithering System"; ui_type = "combo"; ui_items = "Off\0Ordered\0Blue Noise\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Dithering system' selector, applied to this effect's composite output after debanding: Off, Ordered (deterministic 8x8 Bayer) or Blue Noise (the framework-shared original high-pass-ranked dither tile, point-sampled and tiled). Both are temporally stable and bounded to half an LSB of the resolved output bit depth. Applies only while 'Override Debanding & Dithering' is enabled."; > = 0;
uniform float EFX_DOF_DitherStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Dithering Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Per-effect counterpart of the framework's 'Dithering strength' slider: 1.0 is the classic full-scale dither (+/- 0.5 LSB of the resolved output bit depth). Applies only while 'Override Debanding & Dithering' is enabled."; > = 1.0;
uniform int EFX_DOF_OutputBitDepth < ui_category = "Debanding & Dithering"; ui_label = "Output Bit Depth"; ui_type = "combo"; ui_items = "Auto\06-bit\08-bit\010-bit\016-bit\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Output bit depth' selector: Auto resolves through ReShade's documented runtime macros (reported back-buffer depth, 10 bits on the HDR10 encodings, half an FP16 mantissa step on scRGB); the manual entries override the detection. Applies only while 'Override Debanding & Dithering' is enabled."; > = 0;

uniform int EFX_DOF_Debug < ui_category = "Debug"; ui_label = "Debug View"; ui_type = "combo"; ui_items = "Normal\0Split Screen A/B\0Raw Effect\0Absolute Difference\0Signed Contribution\0Depth Buffer\0Circle of Confusion / Depth\0Near Layer\0Far Layer\0Near/Far Classification\0Focus Target & Depth\0Banding Detection\0Debanding Contribution\0Dithering Signal\0\0Sky Gradient\0Sky Presence\0Sun Disk\0Aerial Perspective"; ui_tooltip = "Diagnostic views; 0-5 follow the shared EchelonFX debug contract (Normal, Split Screen A/B against the framework-captured pristine frame, Raw Effect, Absolute Difference, Signed Contribution and the Depth Buffer layer view), 6 shows the circle of confusion ramp (red), the near/far classification (green) and the signed out-of-focus distance (blue), 7-9 show the near layer, the far layer and the near/far classification field (magenta means no usable depth), and 10 dims the linearized depth, tints the resolved focal band green and marks the active focus target with a magenta crosshair (autofocus target, or the mouse position while Mouse-driven focus is enabled). Views 11-13 show the shared Debanding & Dithering diagnostics: 11 Banding Detection (green acceptance evidence of the debanding neighborhood over a dimmed image), 12 Debanding Contribution (signed processed-minus-composite x4) and 13 Dithering Signal (the bounded dither offset x8 at the resolved bit depth and strength). Debug views never modify settings or the non-debug rendering path. Views 14-17 show the sky gradient, sky-presence mask, sun disk and aerial-perspective mask.";  ui_category_closed = 1;> = 0;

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
// Thin-lens circle of confusion (the Physically-based Bokeh implementation):
// the near/far asymmetry that linear ramps miss. The standard thin-lens
// form |CoC| ∝ |s - s_f| / s produces the asymmetric shape directly:
// for near-side samples (s < s_f) the denominator s is smaller, so the
// CoC grows faster than on the far side at the same |delta| — exactly
// the near-heavy/far-light character of a real cinema lens. The
// FocalLength^2/FNumber (lensScale) is the working-f-number form that
// scales the lens-derived blur. The Intensity slider is the blur-scale
// multiplier (default 1.0 = lens-true). The 1e-3 epsilon on the depth
// denominator guards near-plane samples (depth = 0, the focus fallback)
// without introducing a singularity: the formula is well-defined for
// every depth > 0 and has no zero-crossing. The prior 1/(focus - delta)
// form was the inverse of the correct asymmetry AND blew up at depth =
// 2*focus (where focus - delta = 2*focus - depth crosses zero); the
// simpler |delta|/depth form eliminates both the singularity and the
// backwards asymmetry in one expression.
float EFX_DOF_CoCRampPhysical(float depth, float focus)
{
    float delta = depth - focus;
    float range = EFX_DOF_FocalRange(delta);
    float lensScale = (EFX_DOF_FocalLength * EFX_DOF_FocalLength) / max(EFX_DOF_FNumber, 1.0);
    // Standard thin-lens CoC: |CoC| = lensScale * |s - s_f| / s. The near-
    // side asymmetry (depth < focus divides by a smaller depth, giving a
    // larger CoC than the symmetric abs(delta) form) emerges directly.
    // The 1e-3 floor on depth keeps the form defined at the near plane
    // (depth = 0) without introducing a singularity — unlike the prior
    // 1/(focus - delta) form, this denominator never crosses zero.
    float depthGuarded = max(depth, 1.0e-3);
    float physicalCoC = abs(delta) * lensScale / depthGuarded;
    float centerCoC = saturate(physicalCoC / range * max(EFX_DOF_Intensity, 0.0));
    return centerCoC;
}

float EFX_DOF_CoCRamp(float depth, float focus)
{
    // Impl 5 routes through the thin-lens form (the near/far asymmetry);
    // every other implementation uses the linear ramp below. The branch is
    // uniform-coherent (fxc flattens it at compile time).
    if (EFX_DOF_Implementation == 5)
        return EFX_DOF_CoCRampPhysical(depth, focus);
    float delta = depth - focus;
    float range = EFX_DOF_FocalRange(delta);
    float centerCoC = saturate(abs(delta) / range * max(EFX_DOF_Intensity, 0.0));
    return centerCoC;
}

// Near-field classification gate in [0,1] for a signed CoC value (negative =
// nearer than focus). The transition band is fixed at the shipped default
// width (the retired Foreground Occlusion slider's default-position value
// 0.0074): the control was removed after review found no meaningful visual
// contribution, so the band stays constant.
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

// Shared per-tap weight for the depth-aware kernels: kernel geometry, field
// classification, the tap's own circle of confusion and the continuous
// depth-edge rejection. The former Edge protection
// fourth-power rejection was removed together with its control (no
// meaningful visual contribution); centerCoC stays in the signature so the
// shared weight chain's call sites remain uniform.
//
// SOTA bilateral refinement: the depth-edge
// rejection is now a COC-NORMALIZED bilateral weight. The absolute depth
// delta is divided by the tap's effective CoC radius so the rejection is
// scale-invariant: a 0.05 depth delta on a fully-defocused tap (radius 5px)
// is rejected as softly as the same delta on a half-defocused tap (radius
// 2.5px), where the absolute depth delta alone would reject both equally.
// This is the bilateral form that prevents the foreground bleeding into
// the background (the classic backgather halo) without softening the in-
// focus detail (the absolute form over-rejected at small CoC, leaving
// visible double-edges at sharp silhouettes). The min(tapCoC, centerCoC)
// floor keeps the rejection's CoC reference the smaller of the two so a
// tap sitting at a depth discontinuity is rejected on the SIDE OF THE
// DISCONTINUITY IT CROSSES (the lens-correct behavior; the prior form's
// centerCoC-only reference let a near-field tap fully bleed across a
// silhouette when the center was far-field). A 0.0 floor on the CoC
// denominator keeps the form defined for in-focus taps (1/(1 + inf)=0).
float EFX_DOF_TapWeight(float spatial, float tapGate, float tapCoC, float centerCoC, float depthDelta)
{
    float cocWeight = lerp(0.20, 1.0, tapCoC);
    float cocRef = max(min(tapCoC, centerCoC), 0.015);
    float bilateral = depthDelta / max(cocRef, EFX_EPSILON);
    // Fixed bilateral scale (8.0): the former DepthSensitivity-scaled ladder
    // was removed together with its control; the constant 8.0 keeps a
    // reasonable, perceptible bilateral rejection (a depth delta equal to
    // the CoC reference gives depthEdge ~ 0.11) without the slider's range.
    float depthEdge = rcp(1.0 + bilateral * 8.0);
    return spatial * tapGate * cocWeight * depthEdge;
}

// Highlight-aware bokeh weight: taps brighter than the Bokeh Threshold
// carry proportionally more energy (classic photographic bokeh behavior).
// Bokeh Intensity is no longer saturated at 1.0 (the slider reaches 4.0) so
// the bokeh can be driven brighter; the gather stays energy-normalized
// because these weights feed the shared weight sum.
// Highlight excess (0 = at or below the Bokeh Threshold, 1 = full highlight).
// Shared by the inline bokeh weight (EFX_DOF_Accumulate / EFX_DOF_AccumulateCenter)
// and the Bokeh Tint so the tint applies only to the shaped bokeh
// discs (the highlight taps that form them), never to the general defocus blur.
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
    bool   bokehWeight;
    bool   skyEnabled;
    int skyDepthLayer;
    float skyDepthNearBound;
    float skyDepthFarBound;
    float skyDepthCull;
    float skyDepthBaseline;
    bool skyDepthUsable;
    float3 bokehTint;     // the resolved disc tint (the centralized Custom
                          // Preset table): multiplies the highlight discs'
                          // COLOR through the excess-gated lerp in the
                          // accumulation. 1.0 (Source) keeps each tap's own
                          // scene color - the neutral multiplier.
    float  colorScale;    // per-tap COLOR scale: multiplies the accumulated
                          // color only, never the weight sum. The optical
                          // cat's-eye darkens the bokeh disc rim WITHOUT
                          // collapsing the layer coverage (the former form
                          // scaled the tap weights, so weightSum shrank at
                          // the screen edges and the composite blended the
                          // sharp source back in - the blur vanished toward
                          // the frame edges instead of only dimming the rim).
                          // 1.0 everywhere else.
};

// One accumulation tap. Depth-aware kernels sample the tap depth and run the
// full shared weight chain; the depth-free Fast Defocus kernel applies the
// geometry weight only. The bokeh implementations
// additionally tint ONLY the shaped bokeh discs (the highlight
// taps that form them): the Bokeh Tint factor
// is gated by the tap's highlight excess, so the general defocus blur keeps
// the source color and the soft filmic profile.

/* Generate atmosphere on scene samples before near/far gathers. */
void EFX_DOF_ApplySky(inout float3 color, float2 uv, float depth, EFX_DepthState depthState,
                      out float3 skyGradient, out float skyPresence, out float sunDisk,
                      out float aerialPresence)
{
    float skyHeight = smoothstep(EFX_DOF_SkyHorizonHeight - EFX_DOF_SkyHorizonSoftness,
                                 EFX_DOF_SkyHorizonHeight + EFX_DOF_SkyHorizonSoftness, uv.y);
    float zenithWeight = 1.0 - skyHeight;
    float hazeWeight = skyHeight * saturate(EFX_DOF_SkyTurbidity / 10.0);
    skyGradient = lerp(EFX_DOF_SkyHorizonColor, EFX_DOF_SkyZenithColor, zenithWeight);
    skyGradient = lerp(skyGradient, EFX_DOF_SkyHorizonColor, hazeWeight * 0.25);

    float azimuth = radians(EFX_DOF_SkySunAzimuth);
    float elevation = radians(EFX_DOF_SkySunElevation);
    float2 sunUV = float2(0.5 + cos(azimuth) * cos(elevation) * 0.45,
                          EFX_DOF_SkyHorizonHeight - sin(elevation) * 0.42);
    float sunDistance = length((uv - sunUV) * float2(1.0, 0.75));
    sunDisk = saturate(1.0 - sunDistance / max(EFX_DOF_SkySunSize, 0.001));
    sunDisk *= (EFX_DOF_SkySunElevation > 0.0) ? 1.0 : 0.0;
    float3 sunColor = lerp(EFX_DOF_SkyHorizonColor, float3(1.0, 0.95, 0.78),
                           EFX_DOF_SkySunIntensity / 8.0);
    float3 skyResult = skyGradient + sunColor * sunDisk * sunDisk * EFX_DOF_SkySunIntensity;

    skyPresence = 0.0;
    aerialPresence = 0.0;
    float3 result = color;
    float region = 0.0;
    if (EFX_DOF_SkyImplementation == 0)
    {
        float depthMask = depthState.usable ? smoothstep(0.70, 0.95, depth) : 1.0;
        float screenMask = 1.0 - smoothstep(EFX_DOF_SkyHorizonHeight - EFX_DOF_SkyHorizonSoftness,
                                             EFX_DOF_SkyHorizonHeight + EFX_DOF_SkyHorizonSoftness, uv.y);
        skyPresence = saturate(screenMask * depthMask);
        result = lerp(color, skyResult, skyPresence);
        region = depthState.usable
            ? EFX_Kernel_DepthGateD(depth, depthState, skyPresence)
            : skyPresence;
    }
    else if (EFX_DOF_SkyImplementation == 1 && depthState.usable)
    {
        float aerial = smoothstep(EFX_DOF_SkyAerialStart, EFX_DOF_SkyAerialEnd, depth)
                     * EFX_DOF_SkyAerialStrength;
        float3 aerialHaze = lerp(EFX_DOF_SkyHorizonColor, skyGradient, 0.35);
        float3 desaturated = EFX_Luma(color).xxx;
        float3 farScene = lerp(color, desaturated, EFX_DOF_SkyAerialDesaturation);
        result = lerp(color, lerp(farScene, aerialHaze, aerial), aerial);
        skyPresence = aerial;
        aerialPresence = aerial;
        region = EFX_Kernel_DepthGateD(depth, depthState, aerial);
    }
    if (EFX_DOF_SkyEnable && EFX_DOF_Strength > 0.0 && EFX_DOF_SkyStrength > 0.0)
        color = lerp(color, result, saturate(EFX_DOF_SkyStrength) * saturate(region));
}

void EFX_DOF_Accumulate(float2 uv, float spatial, EFX_DOF_LayerCtx ctx, inout float3 accum, inout float weightSum)
{
    // The tap fetches go straight to the shared samplers: EFX_SampleColor and
    // EFX_SampleDepth both route through EFX_ClampUV internally, so the former
    // explicit clamp here recomputed the identical clamped coordinate a second
    // (and third, per depth-aware tap) time per tap - clamp(clamp(uv)) is
    // exactly clamp(uv), so passing uv unchanged is bit-identical and drops
    // one redundant clamp per gather tap (up to 64+ taps per half-res pixel
    // on the Polygonal Bokeh kernels).
    float3 tapColor = EFX_SampleColor(uv).rgb;
    float tapDepth = ctx.centerDepth;
    if (ctx.depthAware || (ctx.skyEnabled && ctx.skyDepthUsable))
        tapDepth = EFX_SampleDepth(uv);
    if (ctx.skyEnabled)
    {
        EFX_DepthState skyDepthState;
        skyDepthState.layer = ctx.skyDepthLayer;
        skyDepthState.nearBound = ctx.skyDepthNearBound;
        skyDepthState.farBound = ctx.skyDepthFarBound;
        skyDepthState.cull = ctx.skyDepthCull;
        skyDepthState.baseline = ctx.skyDepthBaseline;
        skyDepthState.usable = ctx.skyDepthUsable;
        float3 skyGradient;
        float skyPresence, sunDisk, aerialPresence;
        EFX_DOF_ApplySky(tapColor, uv, tapDepth, skyDepthState,
                         skyGradient, skyPresence, sunDisk, aerialPresence);
    }
    float tapCoC = ctx.centerCoC;
    float w = spatial;
    if (ctx.depthAware)
    {
        float tapSigned = tapDepth - ctx.focus;
        float tapGate = EFX_DOF_ClassificationGate(tapSigned, ctx.nearLayer, ctx.hardMode);
        tapCoC = EFX_DOF_CoCRamp(tapDepth, ctx.focus);
        w = EFX_DOF_TapWeight(spatial, tapGate, tapCoC, ctx.centerCoC, abs(ctx.centerDepth - tapDepth));
    }
    if (ctx.bokehWeight)
    {
        // The Bokeh Tint applies ONLY to the shaped bokeh
        // discs (the highlight taps), gated by the tap's highlight excess, so
        // the general defocus blur is untouched. Bit-identical at the default
        // (Bokeh Tint Mode Source): the resolved tint is exactly 1.0, so the
        // excess-gated lerp is a no-op and every tap keeps its own color.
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
        float tapGate = EFX_DOF_ClassificationGate(tapDepth - ctx.focus, ctx.nearLayer, ctx.hardMode);
        w = EFX_DOF_TapWeight(1.5, tapGate, ctx.centerCoC, ctx.centerCoC, 0.0);
    }
    if (ctx.bokehWeight)
    {
        // Same bokeh-disc-only tint and sharpness gating as EFX_DOF_Accumulate:
        // the center tap's own highlight excess drives both, so the center
        // contribution matches the ring taps (bit-identical at the defaults -
        // the resolved Source tint is exactly 1.0).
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

// Shared axial/diagonal tap ladder (implementations 0, 1, 3 and 4). The
// center tap is consumed by the caller through EFX_DOF_AccumulateCenter (its
// color/depth texels are already fetched); this ladder contributes the rings.
// Taps grow monotonically with quality: 4 (Performance), 8 (Balanced), 12
// (Quality), 20 (Ultra) ring taps plus the center. px already carries the
// field radius and any anamorphic stretch.
void EFX_DOF_Ladder(float2 uv, float2 px, int quality, EFX_DOF_LayerCtx ctx, inout float3 accum, inout float weightSum)
{
    // Tier-invariant reach: every tier's OUTERMOST ring lands at exactly px
    // (the field radius), so the tiers densify the core of the same disc and
    // never enlarge it - the former raw offsets reached 1.8x (Quality) and
    // 3.68x (Ultra) the radius, so "largest blur radius in pixels" held only
    // at Performance/Balanced and Ultra's disc was 3.7x Performance's.
    px *= (quality >= 3) ? (1.0 / 3.677) : ((quality >= 2) ? (1.0 / 1.8) : 1.0);
    EFX_DOF_Accumulate(uv + px * float2( 1.0, 0.0), 1.0, ctx, accum, weightSum);
    EFX_DOF_Accumulate(uv + px * float2(-1.0, 0.0), 1.0, ctx, accum, weightSum);
    EFX_DOF_Accumulate(uv + px * float2(0.0,  1.0), 1.0, ctx, accum, weightSum);
    EFX_DOF_Accumulate(uv + px * float2(0.0, -1.0), 1.0, ctx, accum, weightSum);
    if (quality >= 1)
    {
        EFX_DOF_Accumulate(uv + px * float2( 0.70710678,  0.70710678), 0.85, ctx, accum, weightSum);
        EFX_DOF_Accumulate(uv + px * float2(-0.70710678,  0.70710678), 0.85, ctx, accum, weightSum);
        EFX_DOF_Accumulate(uv + px * float2( 0.70710678, -0.70710678), 0.85, ctx, accum, weightSum);
        EFX_DOF_Accumulate(uv + px * float2(-0.70710678, -0.70710678), 0.85, ctx, accum, weightSum);
    }
    if (quality >= 2)
    {
        EFX_DOF_Accumulate(uv + px * float2( 1.8, 0.0), 0.45, ctx, accum, weightSum);
        EFX_DOF_Accumulate(uv + px * float2(-1.8, 0.0), 0.45, ctx, accum, weightSum);
        EFX_DOF_Accumulate(uv + px * float2(0.0,  1.8), 0.45, ctx, accum, weightSum);
        EFX_DOF_Accumulate(uv + px * float2(0.0, -1.8), 0.45, ctx, accum, weightSum);
    }
    if (quality >= 3)
    {
        EFX_DOF_Accumulate(uv + px * float2( 2.6,  2.6), 0.28, ctx, accum, weightSum);
        EFX_DOF_Accumulate(uv + px * float2(-2.6,  2.6), 0.28, ctx, accum, weightSum);
        EFX_DOF_Accumulate(uv + px * float2( 2.6, -2.6), 0.28, ctx, accum, weightSum);
        EFX_DOF_Accumulate(uv + px * float2(-2.6, -2.6), 0.28, ctx, accum, weightSum);
        EFX_DOF_Accumulate(uv + px * float2( 3.4, 0.0), 0.22, ctx, accum, weightSum);
        EFX_DOF_Accumulate(uv + px * float2(-3.4, 0.0), 0.22, ctx, accum, weightSum);
        EFX_DOF_Accumulate(uv + px * float2(0.0,  3.4), 0.22, ctx, accum, weightSum);
        EFX_DOF_Accumulate(uv + px * float2(0.0, -3.4), 0.22, ctx, accum, weightSum);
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
// disc radius and fade toward a 0.25 floor at the rim. The former uniform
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

// SOTA optical (cat's-eye) vignette: the real-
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
// 0 (the default). The 1.0 floor on the result keeps the cat's-eye from
// inverting at extreme settings; the 0.25 floor matches the aperture
// window's minimum so the outer ring stays at the same minimum brightness.
// The pixel-invariant part of the optical-vignette response (the
// cosine-fourth field factor and the squared field radius), hoisted out of
// the per-ring evaluation: every ring of a layer pixel reads the same
// screen position, so the former per-ring form re-evaluated the identical
// rsqrt/pow pair once per ring (up to 4 times per layer pixel).
// Bit-identical results - the per-ring form below consumes exactly these
// two values.
void EFX_DOF_FieldVignetteBase(float2 uv, out float r2, out float cos4)
{
    float2 d = uv - 0.5;
    r2 = dot(d, d) * 4.0;  // 0 at center, 1 at edge midpoints, 2 at corner
    float cosTheta = rsqrt(1.0 + r2);  // cos(atan(r)) = 1/sqrt(1+r^2)
    cos4 = pow(cosTheta, 4.0);
}

float EFX_DOF_FieldVignette(float r2, float cos4, float ringFraction)
{
    if (EFX_DOF_OpticalVignette <= 0.0) return 1.0;
    // The cat's-eye aperture occlusion: sin(theta) * discRadius, the
    // fraction of the aperture blocked at the field angle for this ring.
    float occlusion = saturate(sqrt(saturate(r2)) * ringFraction * saturate(EFX_DOF_OpticalVignette));
    // Continuous blend from the undarkened ring (1.0 at Optical Vignette 0)
    // to the full cat's-eye model at the 2.0 maximum: the former form applied
    // the cosine-fourth term in full for ANY positive value, so the control
    // was a step for the darkening and a slider only for the occlusion term.
    return lerp(1.0, max(cos4 * (1.0 - occlusion), 0.25), saturate(EFX_DOF_OpticalVignette * 0.5));
}

void EFX_DOF_PolygonLadder(float2 uv, float2 px, int quality, EFX_DOF_LayerCtx ctx, inout float3 accum, inout float weightSum)
{
    // Hoisted field-vignette base (the pixel-invariant cosine-fourth pair):
    // gated on Optical Vignette > 0 so the default configuration pays
    // nothing, and every ring below reuses the one evaluation.
    float fieldR2 = 0.0, fieldCos4 = 1.0;
    if (EFX_DOF_OpticalVignette > 0.0)
        EFX_DOF_FieldVignetteBase(uv, fieldR2, fieldCos4);
    // Performance Opportunity: half-resolution CoC and layer passes with
    // CoC-aware bilinear upsampling would be ~4x faster at Ultra (currently
    // 126 fetches/pixel at full resolution: 4 rings x 8 vertex taps x (1
    // color + ~1 depth midpoint) plus the center tap, all in the
    // half-res-equivalent cost band).
    int vertexCount = EFX_DOF_PolygonVertexCount();
    bool circle = (EFX_DOF_BokehShape == 6);
    int ringCount = quality + 1;
    float rotation = radians(EFX_DOF_BokehRotation);
    const float PI = 3.14159265;
    const float TWO_PI = 6.2831853;
    // Loop-invariant: the polygon apothem cosine depends only on the vertex
    // count - hoisted out of the ring x vertex double loop (bit-identical
    // value; the sibling normalizer already documents this hoist discipline).
    const float apothemCos = cos(PI / (float)vertexCount);
    [unroll]
    for (int ring = 0; ring < 4; ++ring)
    {
        if (ring < ringCount)
        {
            float ringFraction = (float)(ring + 1) / (float)ringCount;
            float ringWeight = EFX_DOF_ApertureWindow(ringFraction);
            // SOTA field-edge cat's-eye the cosine-fourth-law
            // vignette at the pixel's screen position, scaled by the ring's
            // fraction (the cat's-eye narrows the outer rings more than the
            // inner). Bit-identical at OpticalVignette 0 (the field-vignette
            // helper early-outs there). The former inline cat's-eye term
            // (ringFraction^2 * OpticalVignette * 0.5) was removed
            // as redundant with this FieldVignette helper - the two applied
            // the same effect twice (the inline scale-independent form and
            // the screen-position-aware cosine-fourth form).
            // The vignette rides the ctx color scale, NOT the tap weight:
            // scaling the weight shrank weightSum at the screen edges, so the
            // coverage normalizer read a partial gather and the composite
            // blended the sharp source back in - the blur collapsed toward
            // the frame edges instead of only dimming the bokeh rim (the
            // physically modeled effect). Color-only scaling darkens the rim
            // while coverage stays a faithful gather-survival signal. The
            // per-ring copy below carries it (ctx is a by-value struct).
            EFX_DOF_LayerCtx ringCtx = ctx;
            ringCtx.colorScale = EFX_DOF_FieldVignette(fieldR2, fieldCos4, ringFraction);
            [unroll]
            for (int v = 0; v < 8; ++v)
            {
                if (v < vertexCount)
                {
                    float angle = rotation + TWO_PI * ((float)v + (circle ? 0.5 : 0.0)) / (float)vertexCount;
                    EFX_DOF_Accumulate(uv + px * (float2(cos(angle), sin(angle)) * ringFraction), ringWeight, ringCtx, accum, weightSum);
                    // Edge midpoint tap between this vertex and
                    // the next, sample at the polygon edge's midpoint (apothem
                    // radius = ringFraction * cos(pi/N)) to resolve the
                    // polygon outline, not just star taps at vertices. The
                    // midpoint carries half the vertex weight (it samples the
                    // edge between two vertex taps). Circle is exempt (its
                    // ring of 8 taps already forms a smooth perimeter).
                    if (!circle)
                    {
                        float nextAngle = rotation + TWO_PI * ((float)(v + 1)) / (float)vertexCount;
                        float midAngle = (angle + nextAngle) * 0.5;
                        float apothem = ringFraction * apothemCos;
                        EFX_DOF_Accumulate(uv + px * (float2(cos(midAngle), sin(midAngle)) * apothem), ringWeight * 0.5, ringCtx, accum, weightSum);
                    }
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
    // Hoist the uniform-dependent vertex count out of the [unroll] loop
    // (matches the sibling EFX_DOF_PolygonLadder, which hoists it for the
    // same reason): the count depends only on EFX_DOF_BokehShape, so the
    // call is loop-invariant and the explicit local lets the compiler fold
    // it once instead of re-evaluating per ring iteration.
    bool circle = (EFX_DOF_BokehShape == 6);
    int vertexCount = EFX_DOF_PolygonVertexCount();
    float e = 1.5;
    [unroll]
    for (int ring = 0; ring < 4; ++ring)
    {
        if (ring < ringCount)
        {
            float ringFraction = (float)(ring + 1) / (float)ringCount;
            float ringWeight = EFX_DOF_ApertureWindow(ringFraction);
            // Vertex taps + edge-midpoint taps (polygons only, ); the
            // edge midpoint carries half the vertex weight (mirrors the
            // sibling EFX_DOF_PolygonLadder). The inline cat's-eye term was
            // removed (mirrors the ladder); EFX_DOF_FieldVignette is uv-
            // dependent and lives in the ladder only, so the expected value
            // stays the constant coverage normalizer.
            e += (float)vertexCount * ringWeight;
            if (!circle)
                e += (float)vertexCount * ringWeight * 0.5;
        }
    }
    return e;
}

// Anamorphic true-ellipse ladder sweeps taps around a true
// ellipse (cos(theta) * sx, sin(theta) * sy) per ring instead of reusing
// the axial/diagonal EFX_DOF_Ladder. Each tap is placed at (cos(theta),
// sin(theta)) * radius * px, where px already carries the area-preserving
// anamorphic stretch (sx, sy) = (effectiveStretch, rsqrt(effectiveStretch))
// and the optional radial alignment rotation baked in by the dispatch site.
// The sweep distributes taps at evenly-spaced angles on every ring (vs the
// axial/diagonal ladder's alternating 0/90/180/270 and 45/135/225/315
// sets), so the ellipse perimeter is sampled uniformly at every quality
// tier - the stretched smear's silhouette stays a true ellipse, not the
// diamond-square of the axial/diagonal pattern. Tap counts, radii and
// weights mirror EFX_DOF_Ladder exactly so the coverage normalizer
// (EFX_DOF_LadderExpected) stays in sync and brightness is unchanged.
void EFX_DOF_AnamorphicLadder(float2 uv, float2 px, float2 rot, int quality,
                              EFX_DOF_LayerCtx ctx, inout float3 accum, inout float weightSum)
{
    const float TWO_PI = 6.2831853;
    // Radial-alignment rotation (Cinematic Radial's "bend around the
    // center"): rot = (cos(angle), sin(angle)) with angle the radial angle
    // scaled by the Anamorphic Alignment control. Each tap's offset is the
    // per-axis scale (px) applied to the ring direction and THEN rotated, so
    // the swept silhouette is a true rotated ellipse. The former dispatch
    // form rotated the scale vector itself and let the ladder apply it
    // per-axis: offset = (R*s) * dir (a componentwise product) is an
    // axis-aligned ellipse whose semi-axes mix with the angle - at a 45-
    // degree radial angle the two semi-axes equalize and the "rotated"
    // ellipse collapses to a circle while its gather area grows ~40%. At
    // Alignment 0 (the default) rot is the identity and every ring below is
    // bit-identical to the default sweep. rot is uniform-coherent across
    // the whole sweep (per-pixel, not per-tap), so the per-tap cost is two
    // multiply-adds on already-computed directions.
    // Performance ring: 4 taps at radius 1.0, evenly spaced 90 degrees apart.
    [unroll]
    for (int i = 0; i < 4; ++i)
    {
        float theta = TWO_PI * (float)i / 4.0;
        float2 dir = float2(cos(theta), sin(theta));
        dir = float2(dir.x * rot.x - dir.y * rot.y, dir.x * rot.y + dir.y * rot.x);
        EFX_DOF_Accumulate(uv + px * dir, 1.0, ctx, accum, weightSum);
    }
    if (quality >= 1)
    {
        // Balanced ring: 4 more taps at radius 1.0, offset 45 degrees from
        // the Performance ring (combined: 8 taps on the unit ellipse).
        [unroll]
        for (int i = 0; i < 4; ++i)
        {
            float theta = TWO_PI * ((float)i + 0.5) / 4.0;
            float2 dir = float2(cos(theta), sin(theta));
            dir = float2(dir.x * rot.x - dir.y * rot.y, dir.x * rot.y + dir.y * rot.x);
            EFX_DOF_Accumulate(uv + px * dir, 0.85, ctx, accum, weightSum);
        }
    }
    if (quality >= 2)
    {
        // Quality ring: 4 taps at radius 1.8, evenly spaced.
        [unroll]
        for (int i = 0; i < 4; ++i)
        {
            float theta = TWO_PI * (float)i / 4.0;
            float2 dir = float2(cos(theta), sin(theta)) * 1.8;
            dir = float2(dir.x * rot.x - dir.y * rot.y, dir.x * rot.y + dir.y * rot.x);
            EFX_DOF_Accumulate(uv + px * dir, 0.45, ctx, accum, weightSum);
        }
    }
    if (quality >= 3)
    {
        // Ultra rings: 4 taps at radius 2.6 (offset 45 degrees) + 4 taps at
        // radius 3.4, evenly spaced.
        [unroll]
        for (int i = 0; i < 4; ++i)
        {
            float theta = TWO_PI * ((float)i + 0.5) / 4.0;
            float2 dir = float2(cos(theta), sin(theta)) * 2.6;
            dir = float2(dir.x * rot.x - dir.y * rot.y, dir.x * rot.y + dir.y * rot.x);
            EFX_DOF_Accumulate(uv + px * dir, 0.28, ctx, accum, weightSum);
        }
        [unroll]
        for (int i = 0; i < 4; ++i)
        {
            float theta = TWO_PI * (float)i / 4.0;
            float2 dir = float2(cos(theta), sin(theta)) * 3.4;
            dir = float2(dir.x * rot.x - dir.y * rot.y, dir.x * rot.y + dir.y * rot.x);
            EFX_DOF_Accumulate(uv + px * dir, 0.22, ctx, accum, weightSum);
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
    // Field-strength early-out: the field's blur strength scales the radius
    // to exactly 0 below, so every later path of this pass returns zero
    // coverage - and the composite never reads the layer color where the
    // coverage is 0. The whole body, including the back-buffer fetch, folds
    // out for a disabled field (the default Near Blur 0 skips the near pass
    // entirely). The layer debug views keep the kernel alive.
    if (!(debugMode >= 7 && debugMode <= 8) && (nearLayer ? (EFX_DOF_NearBlur <= 0.0) : (EFX_DOF_FarBlur <= 0.0)))
        return 0.0.xxxx;
    float4 src = EFX_SampleColor(uv);
    if (!depthState.usable)
        return float4(src.rgb, 0.0);

    // Tile early-out (bit-identical): the CoC tile pass (EFX_DOF_CoCTilePS)
    // stores the exact unsigned center CoC of this very pixel grid position.
    // A tile value of exactly 0 means centerCoC == 0 here, which forces
    // radius == 0 below and hits the zero-radius bypass - returning the
    // untouched source with zero coverage is then exactly what the kernel
    // would have produced, so the whole gather (and its per-tap depth
    // sampling) is skipped for free in every fully-in-focus region (menus,
    // sky, wide focal ranges).
    if (tex2Dlod(EFX_DOF_CoCTileSampler, float4(uv, 0.0, 0.0)).r <= 0.0)
        return float4(src.rgb, 0.0);

    float centerDepth = EFX_SampleDepth(uv);
    const bool skyEnabled = EFX_DOF_SkyEnable && EFX_DOF_Strength > 0.0 && EFX_DOF_SkyStrength > 0.0;
    if (skyEnabled)
    {
        float3 centerColor = src.rgb;
        float3 skyGradient;
        float skyPresence, sunDisk, aerialPresence;
        EFX_DOF_ApplySky(centerColor, uv, centerDepth, depthState, skyGradient, skyPresence, sunDisk, aerialPresence);
        src.rgb = centerColor;
    }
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
    if (!(debugMode >= 7 && debugMode <= 8) && EFX_Kernel_DepthGateD(centerDepth, depthState, 1.0) <= 0.0)
        return float4(src.rgb, 0.0);

    float focus = tex2Dlod(EFX_DOF_FocusSampler, float4(0.5, 0.5, 0.0, 0.0)).r;
    float signedCoC = centerDepth - focus;
    float centerCoC = EFX_DOF_CoCRamp(centerDepth, focus);
    // Fast Defocus: no per-tap depth to reject through the bilateral chain,
    // so the CoCRamp shaping alone governs its response (the depth-aware
    // implementations express their depth rejection through the bilateral
    // weight in EFX_DOF_TapWeight).
    bool hardMode = (EFX_DOF_Implementation == 1);
    float layerGate = EFX_DOF_ClassificationGate(signedCoC, nearLayer, hardMode);
    if (layerGate <= 0.002)
        return float4(src.rgb, 0.0);

    // Shared circle-of-confusion model: aperture scale and per-field blur
    // multiplier. The blur radius is deliberately tier-INVARIANT (the former
    // form multiplied it by the quality scale, so a preset's defocus size
    // changed with the quality tier - Performance produced ~55% of Ultra's
    // disc at identical settings, and "Maximum Blur Radius" was honored
    // exactly only at Balanced): the quality tiers express their fidelity
    // through the tap density instead (4/8/12/20 ring taps sweeping the SAME
    // disc - Performance shows the coarsest bokeh gradient, Ultra the
    // smoothest), so the slider contract "largest blur radius in pixels,
    // reached at full circle of confusion" holds at every tier and switching
    // tiers never changes a preset's defocus size. Fast Defocus (no per-tap
    // depth) reports the CoC ramp itself as coverage so the composite gate
    // stays monotonic without depth-aware evidence.
    float radius = EFX_DOF_MaxRadius * centerCoC * max(EFX_DOF_Aperture, 0.0)
                 * (nearLayer ? saturate(EFX_DOF_NearBlur) : saturate(EFX_DOF_FarBlur));
    // Bokeh Scale: the shaped-aperture bokeh implementations (Polygonal,
    // Anamorphic and Physically-based) scale the gather radius uniformly in
    // both axes so the bokeh shapes enlarge (or shrink below 1.0) without
    // touching the focus solve or the field classification.
    if (EFX_DOF_Implementation == 3 || EFX_DOF_Implementation == 4 || EFX_DOF_Implementation == 5)
        radius *= max(EFX_DOF_BokehScale, 0.05);
    // Zero-radius exact bypass: with the aperture closed (Aperture 0), the
    // radius ceiling at 0 or a field multiplier at 0 no blur radius exists, so
    // the kernel cannot produce defocus. Without this guard the half-texel
    // floor of the tap spacing below (max(radius, 0.5)) still gathered a
    // subtle half-texel blur where the documented contract promises none
    // ("0 closes the aperture entirely", "0 keeps the foreground sharp"), and
    // both half-resolution gathers ran for nothing. Returning the untouched
    // source with zero coverage makes the contract exact and skips the kernel.
    if (radius <= 0.0)
        return float4(src.rgb, 0.0);
    bool depthAware = (EFX_DOF_Implementation != 0);
    float coverage = depthAware ? 0.0 : centerCoC;
    float2 px = ReShade::PixelSize * max(radius, 0.5);

    EFX_DOF_LayerCtx ctx;
    ctx.focus = focus;
    ctx.centerDepth = centerDepth;
    ctx.centerCoC = centerCoC;
    ctx.nearLayer = nearLayer;
    ctx.hardMode = hardMode;
    ctx.depthAware = depthAware;
    ctx.bokehWeight = (EFX_DOF_Implementation == 3 || EFX_DOF_Implementation == 4 || EFX_DOF_Implementation == 5);
    ctx.skyEnabled = EFX_DOF_SkyEnable && EFX_DOF_Strength > 0.0 && EFX_DOF_SkyStrength > 0.0;
    ctx.skyDepthLayer = depthState.layer;
    ctx.skyDepthNearBound = depthState.nearBound;
    ctx.skyDepthFarBound = depthState.farBound;
    ctx.skyDepthCull = depthState.cull;
    ctx.skyDepthBaseline = depthState.baseline;
    ctx.skyDepthUsable = depthState.usable;
    // The bokeh disc tint, resolved ONCE per pixel through the centralized
    // Custom Preset table (Core/EchelonFX_Common.fxh): Natural is the subtle
    // warm-neutral cast real optical bokeh carries (the same value the
    // Bokeh Tint control defaults to); Chroma couples the disc tint to the
    // CENTER PIXEL's own light-source chromaticity through the local
    // luminance-normalized estimate - no neighborhood fetch, so a bright
    // source elsewhere on screen cannot tint these discs (the ring ghost);
    // Source resolves to the neutral 1.0 multiplier - each tap keeps its own
    // scene color (the shipped Source Color behavior, bit-identical:
    // lerp(tap, tap * 1, excess) = tap); Warm / Cold apply the shared
    // suite-wide palette; Custom multiplies the discs by the Bokeh Tint
    // color. Resolved once here instead of per tap: the excess-gated lerp in
    // the accumulation consumes the same value for every tap of the pixel.
    ctx.bokehTint = 1.0.xxx;
    if (ctx.bokehWeight)
    {
        const float3 bokehChroma = (EFX_DOF_BokehTintMode == EFX_PRESET_CHROMA)
            ? EFX_VCore_LocalChroma(src.rgb) : 1.0.xxx;
        ctx.bokehTint = EFX_ResolveColorPreset(EFX_DOF_BokehTintMode, float3(1.0, 0.96, 0.90),
                                               EFX_DOF_BokehTint, 1.0.xxx, bokehChroma);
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
        float angle = atan2(d.y, d.x);
        float sa, ca; sincos(angle * EFX_DOF_AnamorphicAlignment, sa, ca);
        // True-ellipse sweep the dedicated AnamorphicLadder sweeps
        // taps around a real ellipse per ring (cos(theta) * sx, sin(theta) * sy)
        // instead of the axial/diagonal diamond-square pattern of EFX_DOF_Ladder,
        // and the radial-alignment rotation applies to each tap offset INSIDE
        // the sweep (a rotated ellipse, not a rotated scale vector - the
        // former dispatch rotated the scale and the ladder re-applied it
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
    return float4(accum / max(weightSum, EFX_EPSILON), saturate(coverage));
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
    // Unified depth-presence verdict: the framework's variation scan (texel
    // 1.y) is authoritative when the framework runs; the local
    // *_DepthAvailable (the 4.x bufready_depth source) is the framework-off
    // fallback. ReShade 5.0+ silently drops bufready_depth, so the former
    // local-only early-out fired always on modern ReShade even when depth was
    // genuinely usable - the framework triplet now runs unconditionally and
    // the shared verdict decides (the three control-texel fetches are one
    // cached 10x1 texture, negligible).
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
    if (EFX_DOF_Strength <= 0.0 && !(debugMode >= 7 && debugMode <= 8))
        return 0.0;
    float focus = tex2Dlod(EFX_DOF_FocusSampler, float4(0.5, 0.5, 0.0, 0.0)).r;
    return float4(EFX_DOF_CoCRamp(EFX_SampleDepth(uv), focus), 0.0, 0.0, 1.0);
}

float4 EFX_DOF_NearLayerPS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    // Framework triplet: the layer honors the unified depth-presence
    // verdict (EFX_Kernel_DepthUsable / state.usable) instead of a
    // local-only early-out - ReShade 5.0+ silently drops bufready_depth, so
    // the former local-only check fired always on modern ReShade even when
    // depth was genuinely usable. The three control-texel fetches are one
    // cached 10x1 texture.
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
    // above): the framework's variation verdict when the framework runs, the
    // local *_DepthAvailable when it doesn't. Skips both half-resolution
    // kernel evaluations when depth is unusable (cinematics, menus, or the
    // 5.0+ framework-off path where bufready_depth stays false).
    if (!depthState.usable)
        return 0.0.xxxx;
    return EFX_DOF_FilterLayer(uv, true, quality, depthState, debugMode);
}

float4 EFX_DOF_FarLayerPS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    // Framework triplet (see the near layer pass: the unified depth-presence
    // verdict replaces the former local-only early-out that fired always on
    // ReShade 5.0+ where bufready_depth is silently dropped).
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
        // The exponential glide runs in reciprocal-depth (diopter) space
        // (the depth-of-field reference lineage): a real rack focus covers
        // equal perceived focus travel per equal rotation, which is the
        // reciprocal-space glide - the prior linear-depth lerp crawled
        // through the far field (where small depth deltas are imperceptible)
        // and snapped through the near field (where the same deltas carry
        // the whole focus change). The epsilon floors guard the reciprocals
        // of the near-plane values (focus 0 => 1/1e-4), and the result is
        // saturated back into the normalized depth range on return.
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
// minimal low-cost fringe, FG/BG Separated lenses show more longitudinal
// chromatic shift at the near-focus side (where the magnification asymmetry
// is largest), Polygonal Bokeh concentrates its fringe at the aperture
// polygon's vertex edges, Anamorphic Bokeh stretches its fringe along the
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
// anamorphicStretch factor along x. At zero strength the
// helper short-circuits to a zero delta (bit-identical to the framework CA's
        // (The former `scattering` parameter was removed with the Gaussian
        // scatter blur it fed - the displaced fetches now do a direct
        // back-buffer sample.)
// compatibility but is a deprecated no-op (the displaced fetches now do a
// direct back-buffer sample).
float3 EFX_DOF_AnamorphicFringe(float3 plainSource, float2 uv, float strength,
                                float spread, float anamorphicStretch)
{
    float s = saturate(strength);
    if (s <= 0.0) return 0.0.xxx;
    float sp = max(spread, 0.0);
    // Horizontal stretch factor (the anamorphic squeeze axis), now exposed
    // as the EFX_DOF_CAStreakAxis parameter. 2.0 (the default)
    // stretches the fringe to roughly twice the per-axis width of the
    // standard mode-1 displacement, matching the typical 2x anamorphic
    // squeeze ratio; higher values produce a longer horizontal fringe.
    // Displacement magnitude matches mode-1's per-axis shift (s * 0.05 * sp),
    // stretched along x to match the anamorphic squeeze direction.
    float dx = s * 0.05 * sp * anamorphicStretch;
    float3 c;
    c.r = tex2Dlod(ReShade::BackBuffer, float4(EFX_ClampUV(uv + float2(dx, 0.0)), 0.0, 0.0))[0];
    c.g = plainSource.g;
    c.b = tex2Dlod(ReShade::BackBuffer, float4(EFX_ClampUV(uv - float2(dx, 0.0)), 0.0, 0.0))[2];
    return c - plainSource;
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
    // effect-specific early returns or the shared DD previews. The fetch runs
    // only while a diagnostic view is selected (the composite path pays
    // nothing); with the framework inactive the guard is inert.
    if (debugMode >= 2 && EFX_FWActive && EFX_Kernel_Texel(9).w > 0.5)
        debugMode = 0;
    const int blendMode = EFX_Kernel_PickI(EFX_DOF_OverrideBlend, EFX_DOF_Blend, EFX_FWActive, (int)EFX_FW2.x, EFX_KERNEL_BLEND_MODE);
    const float opacity = EFX_Kernel_PickF(EFX_DOF_OverrideBlend, EFX_DOF_Opacity, EFX_FWActive, EFX_FW2.y, EFX_KERNEL_OPACITY);
    const EFX_DepthState depthState = EFX_Kernel_DepthState(EFX_DOF_OverrideDepth, EFX_DOF_DepthLayer, EFX_DOF_DepthNear, EFX_DOF_DepthFar, EFX_DOF_DepthCull, EFX_DOF_DepthAvailable, EFX_FWActive, EFX_FW0, EFX_FW1);
    const bool skyDebug = (debugMode >= 14 && debugMode <= 17);
    const bool skyEnabled = EFX_DOF_SkyEnable && EFX_DOF_Strength > 0.0 && EFX_DOF_SkyStrength > 0.0;
    bool skyDepthFetched = false;
    float skyDepth = 1.0;
    float3 skyGradient = 0.0.xxx;
    float skyPresence = 0.0;
    float sunDisk = 0.0;
    float aerialPresence = 0.0;
    if (skyEnabled || skyDebug)
    {
        if (depthState.usable)
        {
            skyDepth = EFX_SampleDepth(uv);
            skyDepthFetched = true;
        }
        EFX_DOF_ApplySky(src.rgb, uv, skyDepth, depthState,
                         skyGradient, skyPresence, sunDisk, aerialPresence);
    }
    if (debugMode == 14) return float4(saturate(skyGradient), 1.0);
    if (debugMode == 15) return float4(saturate(skyPresence).xxx, 1.0);
    if (debugMode == 16) return float4(saturate(sunDisk.xxx), 1.0);
    if (debugMode == 17) return float4(saturate(aerialPresence.xxx), 1.0);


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
            float4 EFX_FW4DD = EFX_Kernel_Texel(4);
            float4 EFX_FW5DD = EFX_Kernel_Texel(5);
            const EFX_DebandDitherState ddState = EFX_Kernel_DebandDitherState(EFX_DOF_OverrideDD, EFX_DOF_DebandMode, EFX_DOF_DebandStrength, EFX_DOF_DebandThreshold, EFX_DOF_DebandSampling, EFX_DOF_DitherMode, EFX_DOF_DitherStrength, EFX_DOF_OutputBitDepth, EFX_FWActive, EFX_FW4DD, EFX_FW5DD, (int)EFX_FW2.z);
            finalColor = EFX_Kernel_DebandDither(finalColor, uv, pos.xy, ddState, debugMode, 11);
        }
        return EFX_DebugOutput(src, src, finalColor, debugMode, 0.0.xxx, uv, EFX_FWActive,
                               depthState.layer, depthState.nearBound, depthState.farBound,
                               depthState.cull, depthState.usable);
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
            float4 EFX_FW4DD = EFX_Kernel_Texel(4);
            float4 EFX_FW5DD = EFX_Kernel_Texel(5);
            const EFX_DebandDitherState ddState = EFX_Kernel_DebandDitherState(EFX_DOF_OverrideDD, EFX_DOF_DebandMode, EFX_DOF_DebandStrength, EFX_DOF_DebandThreshold, EFX_DOF_DebandSampling, EFX_DOF_DitherMode, EFX_DOF_DitherStrength, EFX_DOF_OutputBitDepth, EFX_FWActive, EFX_FW4DD, EFX_FW5DD, (int)EFX_FW2.z);
            passColor = EFX_Kernel_DebandDither(passColor, uv, pos.xy, ddState, debugMode, 11);
        }
        return EFX_DebugOutput(src, src, passColor, debugMode, float3(1.0, 0.0, 1.0), uv, EFX_FWActive,
                               depthState.layer, depthState.nearBound, depthState.farBound,
                               depthState.cull, depthState.usable);
    }

    // CA resolution: the fringe applies ONLY while Override Chromatic
    // Aberration is enabled (when it is off the framework applies its CA
    // full-screen and the local fringe must stay zeroed to avoid double-
    // application), so the plumbing below folds into that gate - no CA
    // control-texel fetches ever run while the override is off (the former
    // unconditional PickI/PickF resolution and the framework texel-9 spread
    // fetch resolved values whose override-off results were provably never
    // consumed: caGate is 0 and the fringe block below skips entirely while
    // the override is off, so the collapsed values are bit-identical).
    const int   caMode      = EFX_DOF_OverrideCA ? EFX_DOF_CA : 0;
    const float caStrength  = EFX_DOF_OverrideCA ? EFX_DOF_CAStrength : 0.0;
    // Lens Profile CA source: the shared hardcoded lens description (the red
    // amplitude 1.0, blue amplitude 1.0, radial power 1.0 + s*3.0 form
    // EFX_CA_SourceEx derives from strength). The framework publishes the
    // same values as stub sentinels into control texel 3 .yzw (the retired
    // lens-shape sliders' reserved slots), so the former conditional texel-3
    // fetch returned a provably bit-identical constant - the fetch is gone,
    // matching the AdaptiveLens composite's removal of the same dead fetch.
    const float3 caLens     = EFX_KERNEL_CA_LENS;
    // CA Spread: the local EFX_DOF_CASpread slider. Consumed only inside the
    // override-gated fringe block above (the override-off inheritance of the
    // framework global on texel 9 was dead - see the gate note above - so the
    // EFX_FW9CA conditional fetch is gone). CA Scattering was removed (the
    // EFX_DOF_CAScattering slider was retired); the displaced-source fetches
    // now do a direct back-buffer sample instead of the Gaussian scatter blur.
    // Deliberately NOT saturate()d: the slider's documented range is 0..2, so
    // clamping at 1.0 would alter the documented widened-fringe settings
    // (the VirtualLights CA whose pooled form saturates tops its spread at 1.0).
    const float caSpread    = EFX_DOF_CASpread;
    // Pooled control-texel fetches: texels 4/5 (the global Debanding &
    // Dithering pair) are consumed only by their override path - the DD stage
    // only runs while Override DD is enabled or a shared DD diagnostic view is
    // selected - so the fetch folds into that condition (bit-identical: the
    // states the skipped fetches would have resolved are never consumed).
    const bool ddNeeded = EFX_DOF_OverrideDD || (debugMode >= 11 && debugMode <= 13);
    float4 EFX_FW4 = ddNeeded ? EFX_Kernel_Texel(4) : float4(0.0, 0.0, 0.0, 0.0);
    float4 EFX_FW5 = ddNeeded ? EFX_Kernel_Texel(5) : float4(0.0, 0.0, 0.0, 0.0);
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
                                                            EFX_DOF_GrainDecorrelation, EFX_FWActive, EFX_FW10, EFX_FW11);

    float focus = tex2Dlod(EFX_DOF_FocusSampler, float4(0.5, 0.5, 0.0, 0.0)).r;
    float depth = skyDepthFetched ? skyDepth : EFX_SampleDepth(uv);
    float signedCoC = depth - focus;
    float coc = EFX_DOF_CoCRamp(depth, focus);
    // EFX_DOF_CoCRamp already applies the shared ramp shaping for
    // every implementation. Fast Defocus keeps the composite's circle-of-
    // confusion gate in sync with the layer passes.
    float nearW = EFX_DOF_NearGate(signedCoC);
    float cocGate = smoothstep(0.01, 0.20, coc);
    float4 nearLayer = tex2Dlod(EFX_DOF_NearLayerSampler, float4(EFX_ClampUV(uv), 0.0, 0.0));
    float4 farLayer = tex2Dlod(EFX_DOF_FarLayerSampler, float4(EFX_ClampUV(uv), 0.0, 0.0));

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
        nearLayer.rgb = EFX_BilateralUpsample(uv, depth, EFX_DOF_NearLayerSampler, liftTexel, EFX_DOF_LiftDepthThreshold);
        farLayer.rgb = EFX_BilateralUpsample(uv, depth, EFX_DOF_FarLayerSampler, liftTexel, EFX_DOF_LiftDepthThreshold);
    }

    float3 defocused;
    float coverage;
    if (EFX_DOF_Implementation == 1)
    {
        // Foreground/Background Separated: the far layer composites over the
        // source first, then the near layer alpha-over on top of it - the
        // correct occlusion order (foreground blur covers background blur,
        // never the reverse). The near layer's full classification weight
        // carries the over-far priority (the retired Foreground Occlusion
        // dominance floor was removed with its control).
        // 'baseColor' avoids the HLSL-reserved word 'base' (fxc rejects it as
        // an identifier even though ReShade's own parser accepts it).
        float3 baseColor = lerp(src.rgb, farLayer.rgb, saturate(cocGate * farLayer.a));
        float nearAlpha = saturate(nearLayer.a * nearW * cocGate);
        defocused = lerp(baseColor, nearLayer.rgb, nearAlpha);
        coverage = saturate(max(farLayer.a * (1.0 - nearW), nearLayer.a * nearW));
    }
    else
    {
        // Symmetric pick: the center pixel's classification chooses the layer.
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
    float fringeGate = EFX_Kernel_DepthGateD(depth, depthState, saturate(cocGate * coverage * fieldBlur));
    // DoF presence: zero in focus, 1 when even slightly defocused. When an
    // Override toggle is on the corresponding effect is scoped exclusively
    // to the visible defocus region by multiplying its contribution by
    // dofPresence. When the Override is off the effect applies normally
    // (scoped by the framework's global settings through the existing gate).
    float dofPresence = saturate(cocGate * coverage * fieldBlur * 4.0);
    // OverrideDepth scopes the depth-gate output itself to the DoF presence
    // (the depth range is already local through the resolved depthState).
    float depthScope = EFX_DOF_OverrideDepth ? dofPresence : 1.0;
    // DoF-specific CA when OverrideCA is on, the CA intensity
    // scales with the defocus amount - physically correct, as real lenses
    // show more chromatic fringing in heavily defocused regions. At coc=0
    // (in focus) CA is zero; at coc>=0.5 CA reaches full strength. The
    // dofPresence gate further scopes the fringe to the visible DoF region
    //. When OverrideCA is off, caGate is 0.0 - the DoF effect
    // applies no CA itself; the Framework handles the full-screen CA (per
    // 's full-screen CA integration, the DoF effect must not duplicate
    // it).
    //
    // Tailored CA per DoF implementation (the multiplier applies only while
    // OverrideCA is on - the framework CA path is unchanged when off):
    //   Fast Defocus (0): CA * 0.5 - minimal low-cost radial shift on the
    //     cheap mode (the cheapest implementation carries the cheapest fringe).
    //   FG/BG Separated (1): standard CA at the baseline 1.0 multiplier. The
    //     former near-field +25% boost was retired together with the
    //     CANearBoost slider; the fringe is scoped to the far field by the
    //     CoC gate below, so the near field carries no local fringe at all.
    //   Soft CoC (2): standard CA at the defocus edges (the baseline).
    //   Polygonal Bokeh (3): CA * 1.2, concentrated at the polygon-vertex
    //     edges (the high-CoC mask emphasizes the defocus rim where the
    //     aperture polygon's vertices form and the chromatic fringe is most
    //     visible; the existing cocGate x coverage x fieldBlur fringe gate
    //     already confines the fringe to that rim).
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
    else if (EFX_DOF_Implementation == 1) implCaMult = 1.0; // far-field-only: no near-field boost
    // The gain scales the vertex-edge concentration ABOVE the neutral 1.2:
    // the former lerp(1.0, gain, coc) made gain 0 and gain 1 (the default)
    // both resolve to the uniform 1.2 - a dead slider across [0, 1].
    else if (EFX_DOF_Implementation == 3) implCaMult = 1.2 * lerp(1.0, 1.0 + EFX_DOF_CABladeEdgeGain, saturate(coc));
    else if (EFX_DOF_Implementation == 5)
    {
        // CA Radial Power: additive CA enhancement for Physically-based
        // Bokeh. Concentrates the CA fringe at the CoC edge (where chromatic
        // separation is most visible). At 1.0 (default) = no change
        // (standard CA); higher values = stronger edge concentration (up to
        // (power) x CA at the CoC edge). The previous pow(saturate(coc),
        // power) form was inverted: with coc < 1, higher powers REDUCED the
        // CA (pow makes sub-1 values smaller), weakening the fringe instead
        // of strengthening it - the opposite of the user's intent.
        float cocEdge = smoothstep(0.3, 0.8, saturate(coc));
        implCaMult = 1.0 + cocEdge * (EFX_DOF_CARadialPower - 1.0);
    }
    // Impls 2 and 4 keep the 1.0 multiplier (4 routes through the shared
    // EFX_CA_Fringe below and stacks its EFX_DOF_CAStreakAxis streak as an
    // additive enhancement; 2 carries the baseline CA). Impl 5 applies an explicit additive
    // edge concentration through EFX_DOF_CARadialPower. The tailored response
    // is preserved bit-for-bit (Impl 1: the baseline multiplier, no
    // near-field boost; Impl 3: 1.2x baseline with no
    // vertex-edge concentration at the default gain 1.0; Impl 5: 1.0 at the
    // default CARadialPower=1.0, additive edge concentration above).
    float dofCaStrength = EFX_DOF_OverrideCA
        ? (caStrength * saturate(coc * 2.0) * implCaMult)
        : caStrength;
    // caGate is 0.0 when OverrideCA is off: the DoF effect applies no CA
    // Itself so the Framework's full-screen CA is not duplicated.
    // When OverrideCA is on the fringe is scoped by fringeGate (which already
    // folds the focus system's circle-of-confusion response, the layer
    // coverage, the active field's blur multiplier and the depth-range band
    // into one gate) * the far-field cutoff saturate(signedCoC * Cutoff). The
    // former fringeGate * depthScope * dofPresence stack multiplied the same
    // defocus-presence product up to three more times (depthScope carries it
    // while Override Depth Buffer is on, dofPresence again on top), so the
    // fringe fell off as the fourth/fifth power of the defocus signal and
    // vanished at moderate defocus - contradicting the documented "CA scales
    // with the CoC" contract. The band and the presence each apply exactly
    // once here. The saturate(signedCoC * EFX_DOF_CAFarFieldCutoff) factor
    // makes the CA EXCLUSIVE
    // to distant (far-field) objects: signedCoC is (depth - focus), negative
    // for near objects, zero at the focus plane, positive for far objects -
    // zero CA at and in front of the focus plane (where the character sits
    // in third-person view), rising to full CA for objects beyond the
    // cutoff's fraction of the maximum circle-of-confusion range past the
    // focus depth, eliminating the chromatic halo ring around nearby
    // subjects the prior soft (1.0 - nearW) gate leaked.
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
        // Every implementation routes through the centralized shared
        // EFX_CA_Fringe, so all five CA implementations (RGB Shift, Radial
        // Zoom, Spectral Dispersion, Spectral Fringe, Lens Profile) produce
        // their own distinct result for EVERY depth-of-field implementation -
        // including Anamorphic Bokeh (the former dedicated
        // anamorphic branch funneled every selected mode into a horizontal
        // mode-1-style displacement, leaving modes 2-5 unreachable for
        // Implementation 4).
        fringeDelta = EFX_CA_Fringe(src.rgb, uv, caMode, dofCaStrength,
                                     caLens, caSpread, 0.0) * caGate;
        // Anamorphic Bokeh additive streak enhancement the
        // CA Streak Axis slider stacks a horizontal displaced-fetch component
        // ON TOP of the selected implementation's fringe (additive, not a
        // replacement) for Implementation 4 only, matching the anamorphic
        // squeeze direction. At the default 2.0 the streak reproduces the
        // shipped horizontal squeeze strength exactly; 0.5 halves it, 4.0
        // doubles it. The component shares the resolved strength/spread and
        // the same far-field caGate as the base fringe, so it scales and
        // scopes identically.
        if (EFX_DOF_Implementation == 4 && caMode > 0)
        {
            fringeDelta += EFX_DOF_AnamorphicFringe(src.rgb, uv, dofCaStrength,
                                                    caSpread, EFX_DOF_CAStreakAxis) * caGate;
        }
    }
    // Presence passed to the shared depth gate. Normal mode (blendMode 0)
    // passes 1.0: its raw layer already carries the circle-of-confusion gate
    // x coverage exactly once (the composite above pre-fades "defocused" by
    // it), and the shared composite contract requires the gate to be applied
    // exactly once - passing it again here would square the defocus fade.
    // The depth-range band still narrows Normal mode through the gate itself.
    // Artistic blend modes keep the gate x coverage presence so they activate
    // only inside the blurred region, as documented. NOTE: for artistic
    // modes the gate x coverage also lives in the pre-faded 'defocused' term
    // above (the shared base layer computation), so the artistic composite
    // fades quadratically at partial defocus - a deliberate, documented
    // behavior: the raw layer for a depth-of-field effect IS the defocused
    // color (cocGate x coverage is the effect, not a region pre-fade), and
    // restructuring the per-implementation defocused paths (impl 1's far-
    // layer composite carries cocGate in baseColor; impls 0/2/3/4 carry it
    // in the symmetric lerp) to skip the pre-fade for artistic modes would
    // change the far layer's CoC gate and is not a contract violation.
    float presence = (blendMode == 0) ? 1.0 : saturate(cocGate * coverage);
    float region = EFX_Kernel_DepthGateD(depth, depthState, presence);
    // Override scoping when OverrideBlend is on the blend region
    // is scoped to the DoF presence; depthScope already carries the
    // OverrideDepth factor from the CA block above so the depth gate output
    // is scoped there too. When both overrides are off the region is
    // unchanged (the framework's global settings apply).
    float effectiveRegion = region * depthScope * (EFX_DOF_OverrideBlend ? dofPresence : 1.0);
    // OverrideBlend scoping when OverrideBlend is on the blend
    // opacity is scoped to the DoF presence so the override's opacity never
    // leaks into pixels with no actual defocus output (where cocGate,
    // coverage or fieldBlur is zero). When the Override is off the framework
    // opacity applies normally.
    float effectiveOpacity = EFX_DOF_OverrideBlend ? opacity * dofPresence : opacity;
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
    // Grain presence: applied exactly once. While Override Depth Buffer or
    // Override Blending Mode is ON the composite's region term already carries
    // the effect presence (depthScope / the OverrideBlend factor), so the
    // grain delta must not pre-scale by it again.
    const float grainPresence = (EFX_DOF_OverrideDepth || EFX_DOF_OverrideBlend) ? 1.0 : dofPresence;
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
            // Override Debanding & Dithering ON: the shared stage is restricted to
            // the areas or regions where the depth of field is active (the visible
            // defocus region). Outside it the composite passes through untouched,
            // which replaces the former strength-scaling form (a proportional fade
            // leaked a residual dither/deband floor into in-focus pixels).
            float4 ddProcessed = EFX_Kernel_DebandDither(finalColor, uv, pos.xy, ddState, debugMode, 11);
            // The shared DD diagnostic views (11-13) return a diagnostic IMAGE,
            // not a processed frame - scoping it by the DoF presence would mix
            // the normal frame into the diagnostic exactly where the defocus
            // is weak. Diagnostic views always show the full preview (the same
            // clean rendering the override-OFF branch below gives them).
            float ddScope = (debugMode >= 11 && debugMode <= 13) ? 1.0 : saturate(dofPresence);
            finalColor = float4(lerp(finalColor.rgb, ddProcessed.rgb, ddScope), finalColor.a);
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
    return EFX_DebugOutput(src, raw, finalColor, debugMode, cocDebug, uv, EFX_FWActive,
                           depthState.layer, depthState.nearBound, depthState.farBound,
                           depthState.cull, depthState.usable);
}

technique EchelonFX_DepthOfField <
    enabled = false;
    ui_label = "EchelonFX | Depth of Field";
    ui_tooltip =
        "********************************************************\n"
        "*                                                      *\n"
        "*              EchelonFX | Depth of Field              *\n"
        "*                                                      *\n"
        "********************************************************\n"
        "\n"
        "Opt-in depth of field with six distinct implementations\n"
        "behind one unified settings contract. A persistent\n"
        "autofocus and half-resolution near/far layer separation\n"
        "complete the stage.\n"
        "\n"
        "Fast Defocus: static depth-ramp defocus disc (default)\n"
        "Foreground/Background Separated: near/far layer split\n"
        "Soft Circle of Confusion: smooth general-purpose defocus\n"
        "Polygonal Bokeh: aperture-shape gather with highlights\n"
        "Anamorphic Bokeh: horizontally stretched aperture\n"
        "Physically-based Bokeh: thin-lens circle of confusion\n"
        "  with near-heavy/far-light asymmetry\n"
        "\n"
        "Requires working game depth.\n"
        "Not a full physical lens renderer.\n"
        "Ships disabled by default.\n"
        "\n"
        "********************************************************\n"
        "";
    ui_category_order = "Depth of Field\0Sky Atmosphere\0Focus System\0Blending\0Film Grain\0Depth Buffer\0Chromatic Aberration\0Debanding & Dithering\0Debug\0";
>
{
    pass FocusSolve { VertexShader = PostProcessVS; PixelShader = EFX_DOF_FocusSolvePS; RenderTarget = EFX_DOF_FocusTex; }
    pass FocusStore { VertexShader = PostProcessVS; PixelShader = EFX_DOF_FocusStorePS; RenderTarget = EFX_DOF_FocusStoreTex; }
    pass CoCTile { VertexShader = PostProcessVS; PixelShader = EFX_DOF_CoCTilePS; RenderTarget = EFX_DOF_CoCTileTex; }
    pass NearLayer { VertexShader = PostProcessVS; PixelShader = EFX_DOF_NearLayerPS; RenderTarget = EFX_DOF_NearLayerTex; }
    pass FarLayer { VertexShader = PostProcessVS; PixelShader = EFX_DOF_FarLayerPS; RenderTarget = EFX_DOF_FarLayerTex; }
    pass Composite { VertexShader = PostProcessVS; PixelShader = EFX_DOF_CompositePS; }
}

