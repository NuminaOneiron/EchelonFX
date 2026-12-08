// ============================================================================
// Header-harness fixture: Daodan / dev/Canvas.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for Daodan's development
// overlay canvas header, which provides a macro suite for drawing overlay
// graphics (curves, scales, boxes) into an off-screen canvas and compositing
// it over the backbuffer. The header's own file comment contains the
// documented example shader; this fixture follows that documented usage
// exactly, with harness-prefixed names. This is harness instrumentation, not
// a shipping shader.
//
// Environment: exactly what the header requires itself. The consumer calls
// CANVAS_SETUP() to create the position/opacity uniforms plus the canvas
// texture, sampler and overlay shader, draws with the CANVAS_DRAW_* macros
// between CANVAS_DRAW_BEGIN/END, and finally invokes CANVAS_TECHNIQUE() to
// publish the two-pass technique (draw into the canvas, then composite it
// over the backbuffer). The technique name is derived from the macro's ref
// argument, so a __harness_-prefixed ref keeps the reserved prefix. The
// drawing helpers use tex2Dsize() and ddx/ddy (shader model 4+ features).
// ============================================================================

#include "ReShade.fxh"
#include "Daodan/dev/Canvas.fxh"

uniform float __harness_Value <
	ui_type = "drag";
	ui_min = 0.0;
	ui_max = 1.0;
	ui_step = 0.001;
	ui_label = "Scale Value";
> = 0.25;

// Set up the canvas at half backbuffer resolution, like the documented
// example (CANVAS_SETUP generates the __harness_Canvas* uniforms, the
// tex__harness_Canvas texture + s__harness_Canvas sampler and the
// __harness_Canvasoverlay compositing pixel shader).
CANVAS_SETUP(__harness_Canvas, BUFFER_WIDTH / 2, BUFFER_HEIGHT / 2)

// Draw into the canvas: static reference lines, one vertical and one
// horizontal scale (vertical and horizontal orientation is picked by the
// scale's aspect ratio inside DrawScale), an animated sine curve and a box.
CANVAS_DRAW_BEGIN(__harness_Canvas, tex2D(ReShade::BackBuffer, texcoord).rgb)
	CANVAS_DRAW_CURVE_XY(__harness_Canvas, float3(1.0, 0.0, 0.0), 0.5 + 0.25 * sin(texcoord.x * 6.2831853))
	CANVAS_DRAW_CURVE_YX(__harness_Canvas, float3(0.0, 1.0, 0.0), 0.5)
	CANVAS_DRAW_SCALE(__harness_Canvas, float3(0.7, 0.7, 0.7), float3(0.3, 0.3, 0.3), int2(0, 11), int2(10, BUFFER_HEIGHT / 2 - 10), __harness_Value, float3(0.0, 1.0, 0.0))
	CANVAS_DRAW_SCALE(__harness_Canvas, float3(0.0, 0.0, 0.0), float3(1.0, 1.0, 1.0), int2(11, 0), int2(BUFFER_WIDTH / 2 - 10, 10), __harness_Value, float3(1.0, 0.0, 1.0))
	CANVAS_DRAW_BOX(__harness_Canvas, float3(0.0, 1.0, 1.0), int2(20, 20), int2(60, 30))
CANVAS_DRAW_END(__harness_Canvas)

CANVAS_TECHNIQUE(__harness_Canvas)
