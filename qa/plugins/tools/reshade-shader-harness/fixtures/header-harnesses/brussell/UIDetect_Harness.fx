// ============================================================================
// Header-harness fixture: brussell / UIDetect.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for the user-editable
// configuration header of brussell's UIDetect 2.2 (CC BY 4.0). The companion
// effect file that consumes this header ships outside this tree, so this
// fixture provides the consumer side: it declares the textures and samplers
// the detection pass needs and implements the documented detection algorithm
// (per-UI AND over the configured pixels, OR across UIs, optional RGB area
// masks, optional inverted mode) wired into the documented three-technique
// load-order contract: UIDetect runs first on the unaltered backbuffer,
// UIDetect_Before saves the unaltered frame, UIDetect_After restores the
// protected UI areas after the effects in between have run. This is harness
// instrumentation, not a shipping shader.
//
// Environment: exactly what the header requires itself. UIDetect.fxh is pure
// configuration (PIXELNUMBER, the UIPixelCoord_UINr / UIPixelRGB arrays and
// the #ifndef-guarded options UIDetect_USE_RGB_MASK / UIDetect_INVERT /
// UIDetect_LEGACYMODE), so the consumer must define the options it wants
// BEFORE including it. The sample mask shipped with the package
// (Textures/brussell/UIDetectMaskRGB.png) is present, so the RGB-mask path is
// enabled here; the mask texture is declared source-only so it keeps its
// native 1920x1080 dimensions (mask convention per the header docs: UI area
// black, everything else white; UIs 1/2/3 map to the R/G/B channels, UIs 4+
// disable effects for the whole screen). Legacy coordinate mode (integer
// texel fetch of pre-2.2 pixel coordinates) is implemented alongside the
// 2.2+ normalized sampling path, exactly as the option documents.
// ============================================================================

#define UIDetect_USE_RGB_MASK 1
#define UIDetect_INVERT 0
#define UIDetect_LEGACYMODE 0

#include "ReShade.fxh"
#include "brussell/UIDetect.fxh"

// Pixel-coordinate sampling of the unaltered backbuffer (UIDetect must be
// first in load order precisely so nothing has altered it yet).
sampler2D samplerUI
{
	Texture = ReShade::BackBufferTex;
	MagFilter = POINT;
	MinFilter = POINT;
	MipFilter = POINT;
};

#if UIDetect_USE_RGB_MASK
texture texUIDetectMaskRGB < source = "UIDetectMaskRGB.png"; > { Format = RGBA8; };
sampler2D samplerUIDetectMaskRGB
{
	Texture = texUIDetectMaskRGB;
	MagFilter = LINEAR;
	MinFilter = LINEAR;
	MipFilter = POINT;
};
#endif

// Per-frame detection state. RGB channels carry the detection result of UIs
// 1/2/3 (one per mask channel); alpha marks "a UI without a mask channel
// (4+) is visible", which disables effects for the whole screen.
texture texUIDetect { Width = BUFFER_WIDTH; Height = BUFFER_HEIGHT; Format = RGBA8; };
sampler2D samplerUIDetect { Texture = texUIDetect; };

// The unaltered frame saved by UIDetect_Before for the restore pass.
texture texUIDetectBackup { Width = BUFFER_WIDTH; Height = BUFFER_HEIGHT; Format = RGBA8; };
sampler2D samplerUIDetectBackup { Texture = texUIDetectBackup; };

uniform float UIDetectTolerance <
	ui_type = "slider";
	ui_min = 0.0;
	ui_max = 0.01;
	ui_step = 0.0001;
	ui_label = "UI Pixel Detection Tolerance";
	ui_tooltip = "Maximum per-channel deviation for a UI pixel to count as detected.";
> = 0.001;

// Compare one configured UI pixel against the backbuffer. Returns 1 when the
// pixel matches the configured RGB value within the tolerance.
float PixelDetect(float2 coord, float3 pixelRGB)
{
	float3 color;

#if UIDetect_LEGACYMODE
	// Pre-2.2 behavior: coordinates are buffer texel indices, fetched directly.
	color = tex2Dfetch(samplerUI, int2(coord.x, coord.y)).rgb;
#else
	// 2.2+ behavior: pixel coordinates sampled through normalized UVs.
	color = tex2D(samplerUI, coord * BUFFER_PIXEL_SIZE).rgb;
#endif

	if (abs(color.r - pixelRGB.r / 255.0) <= UIDetectTolerance &&
		abs(color.g - pixelRGB.g / 255.0) <= UIDetectTolerance &&
		abs(color.b - pixelRGB.b / 255.0) <= UIDetectTolerance)
		return 1.0;
	else
		return 0.0;
}

// Detection pass: UI n is detected when ALL of its configured pixels match.
// The sample configuration in the header defines UIs 1..4.
float4 PS_UIDetect(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
	float3 uiDetected = 0.0;
	bool screenWide = false;

	[unroll]
	for (int ui = 1; ui <= 4; ++ui)
	{
		float uiMatch = 1.0;

		[unroll]
		for (int i = 0; i < PIXELNUMBER; ++i)
		{
			if (UIPixelCoord_UINr[i].z == ui)
				uiMatch = min(uiMatch, PixelDetect(UIPixelCoord_UINr[i].xy, UIPixelRGB[i]));
		}

		if (ui <= 3)
			uiDetected[ui - 1] = uiMatch; // first three UIs map to mask channels
		else
			screenWide = screenWide || uiMatch > 0.5; // UIs 4+ have no mask channel
	}

#if UIDetect_USE_RGB_MASK
	return float4(uiDetected, screenWide ? 1.0 : 0.0);
#else
	// Without masks every detected UI disables effects for the whole screen.
	return float4(uiDetected, (screenWide || uiDetected.x > 0.5 || uiDetected.y > 0.5 || uiDetected.z > 0.5) ? 1.0 : 0.0);
#endif
}

// Save pass: keep a copy of the frame before the protected effects run.
float4 PS_UIDetect_Before(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
	return tex2D(ReShade::BackBuffer, texcoord);
}

// Restore pass: put the unaltered pixels back wherever a detected UI (and
// its mask area, when masks are enabled) must be spared; inverted mode flips
// the decision so effects only show while a UI is visible.
float4 PS_UIDetect_After(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
	float4 color = tex2D(ReShade::BackBuffer, texcoord);        // after protected effects
	float4 orig = tex2D(samplerUIDetectBackup, texcoord);       // saved unaltered frame
	float4 detect = tex2D(samplerUIDetect, texcoord);           // per-UI detection state

#if UIDetect_USE_RGB_MASK
	float4 mask = tex2D(samplerUIDetectMaskRGB, texcoord);      // UI area black, rest white
	float3 area = 1.0 - mask.rgb;                                // UI area 1, rest 0
	float restore = saturate(max(detect.a, dot(detect.rgb * area, 1.0)));
#else
	float restore = detect.a;
#endif

#if UIDetect_INVERT
	restore = 1.0 - restore;
#endif

	return lerp(color, orig, restore);
}

technique __harness_brussell_UIDetect
{
	pass
	{
		VertexShader = PostProcessVS;
		PixelShader = PS_UIDetect;
		RenderTarget = texUIDetect;
	}
}

technique __harness_brussell_UIDetect_Before
{
	pass
	{
		VertexShader = PostProcessVS;
		PixelShader = PS_UIDetect_Before;
		RenderTarget = texUIDetectBackup;
	}
}

technique __harness_brussell_UIDetect_After
{
	pass
	{
		VertexShader = PostProcessVS;
		PixelShader = PS_UIDetect_After;
	}
}
